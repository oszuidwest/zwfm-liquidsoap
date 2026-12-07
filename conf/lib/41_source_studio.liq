# Studio SRT inputs: silence detection and runtime health.

# GET /status providers, registered once per studio input.
let studio_input_status_providers = ref([])

let studio_buffer_seconds = 1.0

# input.srt runs on the sender's clock and buffer() does not absorb drift
# against ours, so playback is resampled. 500 ppm keeps the pitch change under
# one cent.
let studio_drift_max_ratio = 0.0005

# The fill level jitters by tens of milliseconds, so the controller filters it
# and reacts slowly.
let studio_drift_time_constant = 100.0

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
# loop critically without the level filter.
def studio_drift_controller(~target) =
  let tau = studio_drift_time_constant
  let dt = settings.frame.duration()
  let filtered = ref(target)
  let integral = ref(0.0)
  let correction = ref(0.0)

  def update(level) =
    filtered := filtered() + (level - filtered()) * dt * 10.0 / tau
    let deviation = filtered() - target
    let bound = studio_drift_max_ratio
    let wanted = 2.0 * deviation / tau + integral() / (tau * tau)

    # Integrate only while unclamped or unwinding, so a long slew at the limit
    # does not overshoot.
    if
      abs(wanted) < bound or wanted * deviation < 0.0
    then
      integral := integral() + deviation * dt
    end
    correction := max(-bound, min(bound, wanted))
  end

  def ratio() =
    let stretch_ratio = 1.0 - correction()

    # stretch bypasses its resampler at exactly 1.0, which clicks when
    # resampling resumes.
    if stretch_ratio == 1.0 then 1.0 + 1e-12 else stretch_ratio end
  end

  {update = update, ratio = ratio, correction_ppm = {correction() * 1000000.0}}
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

  # Log connection transitions.
  studio.on_connect(synchronous=true, fun () -> log_event(id, "connected"))
  studio.on_disconnect(
    synchronous=true,
    fun () -> log_event(id, "disconnected")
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
      max=1.25,
      switched
    )
  let drift = studio_drift_controller(target=studio_buffer_seconds)
  let corrected = stretch(id="drift_#{id}", ratio=drift.ratio, buffered)

  # stretch also reads the ratio for remaining-duration queries, so the
  # controller advances here, once per frame.
  corrected.on_frame(
    synchronous=true,
    fun () -> drift.update(seconds_of_main(buffered.buffer_length()))
  )

  # Drain into the shared clock so a disconnected standby input's buffer expires
  # and fallback stops treating it as ready.
  output.dummy(
    id="drain_#{id}",
    fallible=true,
    register_telnet=false,
    corrected
  )

  # A final partial frame can arrive after the buffer empties and would play
  # ahead of the next session's audio.
  studio.on_connect(
    synchronous=true,
    fun () ->
      begin
        let residual = seconds_of_main(buffered.buffer_length())
        if
          residual <= settings.frame.duration()
        then
          ignore(buffered.seek(residual))
        end
      end
  )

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
      buffer_seconds = seconds_of_main(buffered.buffer_length()),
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
    description="Show readiness, buffered seconds and drift correction for #{
      id
    }",
    "#{id}.buffer",
    fun (_) ->
      "ready=#{source.is_ready(buffered)}, buffer=#{
        seconds_of_main(buffered.buffer_length())
      }s, drift_correction=#{
        float.truncate(digits=1, drift.correction_ppm())
      }ppm"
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
  corrected
end
