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
  # Filter the bursty fill over 10 s. Keep on-air pitch changes under one cent.
  let tau = 100.0
  let dt = settings.frame.duration()
  let bound = 0.0005
  let nominal = target
  let follow = ref({null})
  let destination = ref((target, {false}))
  let target = ref(target)
  let filtered = ref(target())
  let integral = ref(0.0)
  let correction = ref(0.0)
  let was_live = ref(false)
  let stepped = ref(false)
  let travel = ref(0.)
  let standby = ref({false})
  let moving = {fst(destination()) != target()}
  let off_air = {getter.get(standby())}
  let limit = fun (t) -> max(0.5, min(2.0, t))
  let max_step = 0.1 * dt # Only the unheard input can change delay quickly.

  def shift(delta, valid) =
    if
      not moving() and off_air()
    then
      target := limit(filtered())
      destination := (limit(target() + delta), valid)
    end
  end

  def update(level) =
    let live = not off_air()

    # Rebase before trim or recovery can undo the outgoing studio's alignment.
    if
      was_live() and not live
    then
      shift(0., {true})
    elsif
      abs(filtered() - target()) > 0.25
    then
      shift(target() - limit(filtered()), {true})
    end

    was_live := live

    # An absolute target on air prevents delay accumulating across returns.
    let current = live and not moving() ? nominal : target()
    let (wanted, valid) = destination()
    let next =
      if
        wanted == current
      then
        current
      elsif
        live or not valid()
      then
        destination := (current, {true})
        current
      else
        max(current - max_step, min(current + max_step, wanted))
      end
    let step = next - current
    travel := travel() + step
    stepped := step != 0.0
    target := next
    filtered := filtered() + step + (level - filtered()) * dt * 10.0 / tau
    let deviation = filtered() - next
    let wanted = 2.0 * deviation / tau + integral() / (tau * tau)

    # Freeze the integral while following the programme clock.
    let peer = if live then null else getter.get(follow()) end
    if
      null.defined(peer) and filtered() == limit(filtered())
    then
      correction := null.get(peer) - step / dt
    else
      if abs(wanted) < bound then integral := integral() + deviation * dt end
      correction := max(-bound, min(bound, wanted)) - step / dt
    end
  end

  # Selection can change between the last update and the next pull.
  let rate = {abs(correction()) > bound and not off_air() ? 0. : correction()}
  def ratio() =
    let stretch_ratio = 1.0 / (1.0 + rate())

    # Avoid a click when stretch resumes resampling after an exact 1.0.
    if stretch_ratio == 1.0 then 1.0 + 1e-12 else stretch_ratio end
  end

  {
    update = update,
    ratio = ratio,
    correction_ppm = {rate() * 1000000.0},
    follow = follow,
    rate = rate,
    shift = shift,
    standby = standby,
    target = {target()},
    moving = moving,
    travel = {travel()},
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
    let fill = buffer_seconds()
    drift.update(fill)

    # Allow for any valid standby fill on air, even with no peer. Looking up who
    # is on air is slow, so do that only for a buffer above its target.
    let target = drift.target()
    let highest =
      (fill - target > 0.25 and getter.get(drift.standby())) ? target : 2.0
    let excess = fill - highest - 0.25
    if
      excess > 0.0 and buffered.seek(excess) > 0.0
    then
      mark(
        "buffer trimmed"
      )
    end
  end

  # stretch also reads the ratio for remaining-duration queries, so the
  # controller advances here, once per frame.
  corrected.on_frame(synchronous=true, update)

  # Pad only the meter so a partial last frame cannot offset all later windows.
  let whole = rms.stereo(duration=frame_duration(), mksafe(corrected))
  let late = rms.stereo(duration=frame_duration() / 2., whole)
  output.dummy(id="drain_#{id}", register_telnet=false, late)
  def level() =
    late.generate_frame()
    (whole.rms(), late.rms())
  end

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

  # A partial last frame would delay the next source inside the radio switch.
  let ready = {buffer_seconds() >= 2. * frame_duration()}
  let full = source.available(id="full_#{id}", corrected, ready)
  full.{rms = level, drift = drift, changed = {changed()}}
end
