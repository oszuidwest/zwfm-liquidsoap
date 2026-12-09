# Studio SRT inputs: silence detection and runtime health.

# GET /status providers, registered once per studio input.
let studio_input_status_providers = ref([])

let studio_buffer_seconds = 1.0

# Clamp digital silence so status JSON stays finite.
let studio_level_window_seconds = 0.5
let studio_level_floor_dbfs = -120.0

def studio_level_dbfs(connected, amplitude) =
  if
    connected
  then
    float.truncate(
      digits=1,
      max(studio_level_floor_dbfs, min(0.0, dB_of_lin(amplitude)))
    )
  else
    null
  end
end

# Statistics failures preserve the connection and null only its metrics.
def studio_srt_connection(~input_id, peer, read_stats) =
  let unavailable =
    {
      peer = peer,
      latency_ms = null,
      receive_buffer_ms = null,
      rtt_ms = null,
      dropped_packets_total = null,
      statistics_error = null
    }
  try
    let stats = read_stats()
    {
      ...unavailable,
      latency_ms = stats.msRcvTsbPdDelay,
      receive_buffer_ms = stats.msRcvBuf,
      rtt_ms = stats.msRTT,
      dropped_packets_total = stats.pktRcvDropTotal
    }
  catch err do
    log(
      label="status",
      "Unable to read SRT statistics for #{input_id}: #{error.message(err)}",
      level=2
    )
    {...unavailable, statistics_error = "statistics_unavailable"}
  end
end

# Disconnection outranks silence; a connected input whose buffer is not yet
# ready is still filling.
def studio_input_health(~connected, ~silent, ~ready) =
  if
    not connected
  then
    {status = "down", error = "disconnected"}
  elsif
    silent
  then
    {status = "degraded", error = "silent"}
  elsif
    not ready
  then
    {status = "starting", error = null}
  else
    {status = "ok", error = null}
  end
end

def studio_levels_dbfs(connected, levels) =
  let (left, right) = levels
  {
    left = studio_level_dbfs(connected, left),
    right = studio_level_dbfs(connected, right)
  }
end

# PI controller on the buffer fill level. Kp = 2/tau and Ki = 1/tau^2 damp the
# loop critically without the tau/10 level filter.
def studio_drift_controller(~target) =
  # The fill level jitters by tens of milliseconds, so the controller filters
  # it and reacts slowly.
  let tau = 100.0
  let dt = settings.frame.duration()

  # input.srt runs on the sender's clock and buffer() does not absorb drift
  # against ours, so playback is resampled. 500 ppm keeps the pitch change
  # under one cent.
  let bound = 0.0005
  let destination = ref((target, {false}))
  let target = ref(target)
  let filtered = ref(target())
  let integral = ref(0.0)
  let correction = ref(0.0)
  let stepped = ref(false)
  let standby = ref({false})
  let moving = {fst(destination()) != target()}
  let off_air = {getter.get(standby())}
  let can_shift = {not moving() and off_air()}
  let limit = fun (t) -> max(0.5, min(2.0, t))
  let max_step = 0.01 * dt # Slew at up to 1% off air.

  def update(level) =
    # Drift correction alone takes minutes to recover a large fill error. Off
    # air, rebase at the filtered level and slew back instead.
    if
      abs(filtered() - target()) > 0.25 and can_shift()
    then
      destination := (target(), {true})
      target := limit(filtered())
    end
    let current = target()
    let (wanted, valid) = destination()
    let next =
      if
        wanted != current and not (off_air() and valid())
      then
        destination := (current, {true})
        current
      else
        max(current - max_step, min(current + max_step, wanted))
      end
    let step = next - current
    stepped := step != 0.0
    target := next
    filtered := filtered() + step + (level - filtered()) * dt * 10.0 / tau
    let deviation = filtered() - next
    let wanted = 2.0 * deviation / tau + integral() / (tau * tau)

    # Integrate only while unclamped, so a long slew at the limit does not
    # overshoot.
    if abs(wanted) < bound then integral := integral() + deviation * dt end
    correction := max(-bound, min(bound, wanted)) - step / dt
  end

  def ratio() =
    let stretch_ratio = 1.0 - correction()

    # stretch bypasses its resampler at exactly 1.0, which clicks when
    # resampling resumes.
    if stretch_ratio == 1.0 then 1.0 + 1e-12 else stretch_ratio end
  end

  # Only a standby input moves. A shift or recovery in progress wins; the next
  # measurement repeats a dropped request.
  def shift(delta, valid) =
    if can_shift() then destination := (limit(target() + delta), valid) end
  end
  {
    update = update,
    ratio = ratio,
    correction_ppm = {correction() * 1000000.0},
    shift = shift,
    standby = standby,
    target = {target()},
    moving = moving,
    stepped = {stepped()}
  }
end

# FFmpeg's default MPEG-TS probe queues seconds of live audio after every
# (re)connect; playback starts before buffer() trims that backlog.
let studio_srt_content_type =
  "application/ffmpeg;format=mpegts,probesize=50000,analyzeduration=200000"

# Returns a fallible buffered source; output factories make it safe.
def create_studio_input(~id, ~port) =
  # Require encryption at the SRT listener.
  let studio =
    input.srt(
      id=id,
      port=port,
      enforced_encryption=true,
      passphrase=SRT_PASSPHRASE,
      content_type=studio_srt_content_type
    )

  # Pass-through meters preserve the downstream audio.
  let rms_meter =
    rms.stereo(id="rms_#{id}", duration=studio_level_window_seconds, studio)
  let peak_meter =
    peak.stereo(
      id="peak_#{id}",
      duration=studio_level_window_seconds,
      rms_meter
    )

  # Detect and log silence transitions.
  let detected = with_silence_detection(id="detect_#{id}", peak_meter)
  detected.on_blank(
    synchronous=true,
    fun () ->
      log_event(
        id,
        "silence detected"
      )
  )
  detected.on_noise(
    synchronous=true,
    fun () ->
      log_event(
        id,
        "audio resumed"
      )
  )

  # Strip silence so the fallback chain can advance.
  let stripped = with_silence_strip(id="strip_#{id}", detected)

  # Disabling silence detection leaves only disconnection-triggered fallback.
  let switched =
    switch(
      id="#{id}_output",
      track_sensitive=false,
      [
        ({is_silence_detection_enabled()}, stripped),
        ({not is_silence_detection_enabled()}, peak_meter)
      ]
    )

  let buffered =
    buffer(
      id="buffered_#{id}",
      buffer=studio_buffer_seconds,
      max=10.0,
      switched
    )
  let buffer_seconds = {seconds_of_main(buffered.buffer_length())}
  let drift = studio_drift_controller(target=studio_buffer_seconds)
  let drift_ppm = {float.truncate(digits=1, drift.correction_ppm())}
  let corrected = stretch(id="drift_#{id}", ratio=drift.ratio, buffered)
  let frame_duration = settings.frame.duration

  # Connection changes and trims make a running alignment measurement stale.
  let changed = ref(-1)
  def mark(event) =
    changed := clock(corrected.clock).ticks()
    log_event(id, event)
  end
  def on_connect() =
    mark("connected")

    # Discard a final partial frame before the next session's audio.
    let residual = buffer_seconds()
    if residual <= frame_duration() then ignore(buffered.seek(residual)) end
  end
  studio.on_connect(synchronous=true, on_connect)
  studio.on_disconnect(synchronous=true, fun () -> mark("disconnected"))

  def update() =
    # Trim startup bursts here. Keep the writer's overflow limit clear of seek().
    let excess = buffer_seconds() - drift.target() - 0.25
    if
      excess > 0.0 and buffered.seek(excess) > 0.0
    then
      mark(
        "buffer trimmed"
      )
    end
    drift.update(buffer_seconds())
  end

  # stretch also reads the ratio for remaining-duration queries, so the
  # controller advances here, once per frame.
  corrected.on_frame(synchronous=true, update)
  let envelope =
    rms.smooth(id="envelope_#{id}", duration=frame_duration(), corrected)

  # Drain into the shared clock so a disconnected standby input's buffer expires
  # and fallback stops treating it as ready.
  output.dummy(id="drain_#{id}", fallible=true, register_telnet=false, envelope)

  # Reused by GET /status and the local server command.
  def status() =
    let sockets = studio.sockets()
    let connections =
      list.map(
        fun (connection) ->
          begin
            let (peer, raw_socket) = connection
            studio_srt_connection(
              input_id=id,
              peer,
              fun () -> srt.socket(raw_socket).bistats()
            )
          end,
        sockets
      )
    let connected = not list.is_empty(sockets)

    # The detector is only pulled while silence detection is enabled.
    let health =
      studio_input_health(
        connected=connected,
        silent=is_silence_detection_enabled() and detected.is_blank(),
        ready=source.is_ready(buffered)
      )

    {
      name = id,
      status = health.status,
      error = health.error,
      buffer_seconds = buffer_seconds(),
      drift_correction_ppm = drift_ppm(),
      audio =
        {
          rms_dbfs = studio_levels_dbfs(connected, rms_meter.rms()),
          peak_dbfs = studio_levels_dbfs(connected, peak_meter.peak())
        },
      srt = {connected = connected, connections = connections}
    }
  end
  studio_input_status_providers :=
    list.append(studio_input_status_providers(), [status])

  # Surface buffer readiness for clock-drift diagnostics.
  server.register(
    description="Show readiness, buffer, target and drift correction for #{id}",
    "#{id}.buffer",
    fun (_) ->
      "ready=#{source.is_ready(buffered)}, buffer=#{buffer_seconds()}s, target=#{
        drift.target()
      }s, drift_correction=#{drift_ppm()}ppm"
  )

  server.register(
    description="Show SRT latency and receive health for #{id}",
    "#{id}.srt",
    fun (_) ->
      begin
        let snapshot = status()
        let details =
          string.concat(
            separator="; ",
            list.map(
              fun (connection) ->
                if
                  null.defined(connection.statistics_error)
                then
                  "peer=#{connection.peer}, statistics unavailable"
                else
                  "peer=#{connection.peer}, latency=#{
                    connection.latency_ms
                  }ms, buffer=#{connection.receive_buffer_ms}ms, rtt=#{
                    connection.rtt_ms
                  }ms, dropped_total=#{connection.dropped_packets_total}"
                end,
              snapshot.srt.connections
            )
          )

        if
          snapshot.srt.connected
        then
          "connected=true, #{details}"
        else
          "connected=false"
        end
      end
  )
  envelope.{drift = drift, changed = {changed()}}
end
