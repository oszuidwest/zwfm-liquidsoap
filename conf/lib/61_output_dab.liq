# DAB+ EDI output through ODR-AudioEnc.

if
  DAB_ACK_POLL_SECONDS <= 0.0
then
  failwith(
    "Invalid DAB ACK poll interval: require a value greater than 0"
  )
end

if
  DAB_ACK_WARN_SECONDS < 0
  or DAB_ACK_DOWN_SECONDS <= DAB_ACK_WARN_SECONDS
  or DAB_ACK_STARTUP_GRACE_SECONDS < 0
then
  failwith(
    "Invalid DAB ACK thresholds: require 0 <= warning < down and startup grace \
     >= 0"
  )
end

# Public states: disabled, unmonitored, starting, ok, degraded or down.
let dab_ack_status = ref({status = "disabled", destinations = [], error = null})

# Keep encoder failures visible between monitor ticks.
let dab_encoder_error_hold_seconds = 30.0
let dab_encoder_error_at = ref(0.0)

# Ignore ticks and interrupted polls during scheduler shutdown.
let dab_ack_monitor_running = ref(false)
on_shutdown(fun () -> dab_ack_monitor_running := false)

# A child that exits before Liquidsoap has closed its stdin makes process.run
# fail, so the shell waits for that first. With --foreground, timeout reaps ss
# itself; Liquidsoap runs as PID 1 and would leave a zombie.
let dab_ss_command =
  "read -r _; exec timeout --foreground -s KILL 4 ss -tinpHO"

# Track the last established socket and ACK progress per destination.
let dab_ack_progress = ref([])

def dab_destination_urls(destinations) =
  list.map(
    fun (destination) -> string.trim(destination),
    string.split(separator=",", destinations)
  )
end

def dab_edi_args(destinations) =
  let destinations = dab_destination_urls(destinations)
  if
    list.exists(fun (destination) -> destination == "", destinations)
  then
    failwith(
      "Invalid DAB EDI destinations: empty destination"
    )
  end
  list.map(fun (destination) -> "--edi=#{destination}", destinations)
end

let dab_no_metrics =
  {
    tcp_state = (null : string?),
    bytes_sent = (null : int?),
    bytes_acked = (null : int?),
    send_queue_bytes = (null : int?),
    unacked_segments = (null : int?),
    retransmissions = (null : int?)
  }
let dab_no_socket =
  {connection = "", address = "", port = "", metrics = dab_no_metrics}

# ODR-AudioEnc uses IPv4. Split the peer once and match the whole address.
def dab_parse_encoder_sockets(ss_output) =
  def parse(line) =
    let [state, _, queue, local, peer, ..._] = r/ +/.split(line)
    let [address, port] = r/:/.split(peer)
    def counter(pattern) =
      null(int_of_string(list.assoc(default="0", 1, pattern.exec(line))))
    end
    {
      connection = "#{local}>#{peer}",
      address = address,
      port = port,
      metrics =
        if
          state == "ESTAB"
        then
          {
            tcp_state = null(state),
            bytes_sent = counter(r/ bytes_sent:(\d+)/),
            bytes_acked = counter(r/ bytes_acked:(\d+)/),
            send_queue_bytes = null(int_of_string(queue)),
            unacked_segments = counter(r/ unacked:(\d+)/),
            retransmissions = counter(r/ retrans:\d+\/(\d+)/)
          }
        else
          {...dab_no_metrics, tcp_state = null(state)}
        end
    }
  end
  list.map(
    parse,
    list.filter(
      fun (line) -> r/"odr-audioenc"/.test(line),
      string.split(separator="\n", ss_output)
    )
  )
end

def dab_read_encoder_sockets(command) =
  let result = process.run(command)
  if
    result.status != "exit" or result.status.code != 0
  then
    error.raise(
      error.failure,
      "ss: #{result.status} #{result.status.code} #{string.trim(result.stderr)}"
    )
  end
  dab_parse_encoder_sockets(result.stdout)
end

def dab_destination_record(
  ~metrics=dab_no_metrics,
  ~ack_age=null,
  ~failure=null,
  destination,
  status
) =
  {
    destination = destination,
    status = status,
    tcp_state = metrics.tcp_state,
    ack_age_seconds = (ack_age : int?),
    bytes_sent = metrics.bytes_sent,
    bytes_acked = metrics.bytes_acked,
    send_queue_bytes = metrics.send_queue_bytes,
    unacked_segments = metrics.unacked_segments,
    retransmissions = metrics.retransmissions,
    error = (failure : string?)
  }
end

# Keep configured destinations visible when metrics are unavailable.
def dab_configured_destinations(status, failure) =
  list.map(
    fun (destination) ->
      dab_destination_record(failure=failure, destination, status),
    dab_destination_urls(DAB_EDI_DESTINATIONS)
  )
end

# The port identifies a destination. Only destinations that share a port need
# their address too, because a name lookup can block or fail while audio flows.
def dab_find_socket(sockets, hostname, port, shared_port) =
  let sockets = list.filter(fun (conn) -> conn.port == port, sockets)
  let sockets =
    if
      shared_port and not list.is_empty(sockets)
    then
      let addresses = host.of_name(hostname)?.addresses ?? []
      list.filter(
        fun (conn) ->
          list.exists(fun (ip) -> ip.to_string() == conn.address, addresses),
        sockets
      )
    else
      sockets
    end
  list.find(
    default=list.hd(default=dab_no_socket, sockets),
    fun (conn) -> conn.metrics.tcp_state == null("ESTAB"),
    sockets
  )
end

def dab_check_tcp_destination(now, conn, destination) =
  let {connection, metrics} = conn
  let connected = metrics.tcp_state == null("ESTAB")
  let initial = {connection = "", acked = 0, proven = false, since = now}
  let previous = list.assoc(default=initial, destination, dab_ack_progress())
  let previous =
    if
      previous.since > now or (connected and previous.connection != connection)
    then
      initial
    else
      previous
    end
  let progress =
    if
      connected
    then
      # The handshake alone already counts as one acknowledged byte.
      let acked = null.get(metrics.bytes_acked)
      let advanced =
        null.get(metrics.bytes_sent) > 0 and acked > max(1, previous.acked)
      {
        connection = connection,
        acked = acked,
        proven = previous.proven or advanced,
        since = if advanced then now else previous.since end
      }
    else
      previous
    end
  dab_ack_progress :=
    [
      (destination, progress),
      ...list.assoc.remove(destination, dab_ack_progress())
    ]

  let age = now - progress.since
  let in_startup = connected ? not progress.proven : (progress.connection == "")
  let status =
    if
      in_startup and age <= DAB_ACK_STARTUP_GRACE_SECONDS
    then
      "starting"
    elsif
      not connected
    then
      "down"
    elsif
      progress.proven and age <= DAB_ACK_WARN_SECONDS
    then
      "ok"
    elsif
      age <= DAB_ACK_DOWN_SECONDS
    then
      "degraded"
    else
      "down"
    end
  let failure =
    if
      status_healthy(status)
    then
      null
    elsif
      connected
    then
      "ack_stalled"
    else
      null.defined(metrics.tcp_state) ? "tcp_not_established" : "no_socket"
    end
  dab_destination_record(
    metrics=metrics,
    ack_age=connected ? null(age) : null,
    failure=failure,
    destination,
    status
  )
end

def dab_check_destinations(now, sockets, destinations) =
  def parse(destination) =
    let parts = r/^tcp:\/\/(.+):(\d{1,5})$/.exec(destination)
    (
      destination,
      list.assoc(default="", 1, parts),
      list.assoc(default="", 2, parts)
    )
  end
  let targets = list.map(parse, destinations)
  def check((destination, hostname, port)) =
    if
      not r/^tcp:/.test(destination)
    then
      dab_destination_record(destination, "unmonitored")
    elsif
      hostname == "" or int_of_string(port) > 65535
    then
      dab_destination_record(failure="invalid_destination", destination, "down")
    else
      let shared_port =
        list.exists(
          fun ((other, _, p)) -> other != destination and p == port,
          targets
        )
      let conn = dab_find_socket(sockets, hostname, port, shared_port)
      dab_check_tcp_destination(now, conn, destination)
    end
  end
  list.map(check, targets)
end

# Unmonitored destinations do not count towards the overall status.
def dab_overall_status(destinations) =
  let statuses =
    list.filter(
      fun (status) -> status != "unmonitored",
      list.map(fun (d) -> d.status, destinations)
    )
  let first = list.hd(default="unmonitored", statuses)
  list.for_all(fun (status) -> status == first, statuses) ? first : "degraded"
end

def dab_destination_problems(destinations) =
  string.concat(
    separator="; ",
    list.filter_map(
      fun (d) ->
        null.map(
          fun (error) ->
            "#{d.destination} #{d.status} (#{error})",
          d.error
        ),
      destinations
    )
  )
end

# Aggregate failure details are log-only.
def dab_set_ack_status(status, ~failure=null, ~detail="", ~destinations=null) =
  # Only aggregate failures set the top-level error.
  let failure = if status_healthy(status) then null else failure end
  let destinations =
    destinations ?? dab_configured_destinations(status, failure)

  # Log details only when health changes.
  let previous = dab_ack_status()
  let problems = dab_destination_problems(destinations)
  if
    status != previous.status
    or failure != previous.error
    or problems != dab_destination_problems(previous.destinations)
  then
    let reason =
      if
        null.defined(failure)
      then
        " (#{detail})"
      elsif
        problems != ""
      then
        " (#{problems})"
      else
        ""
      end
    log(
      label="dab",
      "TCP ACK monitor: #{previous.status} -> #{status}#{reason}",
      level=if status_healthy(status) then 3 else 2 end
    )
  end
  dab_ack_status :=
    {status = status, destinations = destinations, error = failure}
end

# Recent encoder failures override ACK health.
def dab_health() =
  let state = dab_ack_status()
  if
    time() - dab_encoder_error_at() < dab_encoder_error_hold_seconds
  then
    {...state, status = "down", error = "encoder_error"}
  else
    state
  end
end

# Include counters only when ACK age is available.
def dab_destination_text(d) =
  let counters =
    null.map(
      fun (ack_age) ->
        "ack_age=#{ack_age}s bytes_sent=#{d.bytes_sent} bytes_acked=#{
          d.bytes_acked
        } send_queue=#{d.send_queue_bytes} unacked=#{d.unacked_segments} \
         retrans=#{d.retransmissions}",
      d.ack_age_seconds
    )
  string.concat(
    separator=" ",
    [
      d.destination,
      d.status,
      ...list.filter_map(fun (part) -> part, [d.error, counters])
    ]
  )
end

def dab_status_text() =
  let health = dab_health()
  let headline =
    null.map(
      fun (code) ->
        "#{health.status}: #{code}",
      health.error
    )
      ?? health.status
  string.concat(
    separator="\n",
    [headline, ...list.map(dab_destination_text, health.destinations)]
  )
end

def dab_ack_monitor_tick(~command=dab_ss_command) =
  if
    dab_ack_monitor_running()
  then
    try
      let destinations =
        dab_check_destinations(
          int_of_float(time()),
          dab_read_encoder_sockets(command),
          dab_destination_urls(DAB_EDI_DESTINATIONS)
        )
      dab_set_ack_status(
        dab_overall_status(destinations),
        destinations=destinations
      )
    catch err do
      if
        dab_ack_monitor_running()
      then
        dab_set_ack_status(
          "down",
          failure="monitor_failed",
          detail="#{err.kind}: #{err.message}"
        )
      end
    end
  end
end

def output_dab_stream(audio_source) =
  if
    DAB_BITRATE != "" and DAB_EDI_DESTINATIONS != ""
  then
    log(
      "DAB+ output enabled - Bitrate: #{DAB_BITRATE}kbps, EDI: #{
        DAB_EDI_DESTINATIONS
      }",
      level=3
    )

    # Isolate DAB in its own clock domain.
    let audio_to_dab = mksafe(buffer(audio_source))

    let pad_args =
      if
        DAB_METADATA_SOCKET == ""
      then
        []
      else
        let pad_size =
          if DAB_METADATA_SIZE != "" then DAB_METADATA_SIZE else "8" end
        ["--pad=#{pad_size}", "--pad-socket=#{DAB_METADATA_SOCKET}"]
      end
    let edi_args = dab_edi_args(DAB_EDI_DESTINATIONS)
    let odr_command =
      process.quote.command(
        "/usr/local/bin/odr-audioenc",
        args=list.flatten(
          [["-i", "-", "--bitrate=#{DAB_BITRATE}", "--sbr"], pad_args, edi_args]
        )
      )

    if
      DAB_ACK_MONITOR_ENABLED
    then
      dab_ack_monitor_running := true
      dab_set_ack_status("starting")
      thread.run(
        fast=false,
        delay=1.0,
        every=max(0.25, DAB_ACK_POLL_SECONDS),
        {dab_ack_monitor_tick()}
      )
    else
      dab_set_ack_status("unmonitored")
    end

    # Restart encoder failures without stopping the radio clock.
    ignore(
      output.external(
        %wav(channels = 2, samplerate = 48000),
        reopen_on_error=fun (err) ->
          begin
            dab_encoder_error_at := time()
            log(
              label="dab",
              "DAB+ encoder error: #{err} - restarting ODR-AudioEnc in 5s",
              level=2
            )
            5.0
          end,
        odr_command,
        audio_to_dab
      )
    )
  else
    log(
      "DAB+ output disabled - DAB_BITRATE and/or DAB_EDI_DESTINATIONS not \
       configured",
      level=3
    )
  end

  server.register(
    description="Show DAB+ TCP acknowledgement health",
    "dab.status",
    fun (_) -> dab_status_text()
  )
end
