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

# Track the last established socket and ACK progress per destination.
let dab_ack_progress = ref([])

def dab_destination_urls(destinations) =
  list.map(string.trim, string.split(separator=",", destinations))
end

let dab_urls = dab_destination_urls(DAB_EDI_DESTINATIONS)

def dab_edi_args(destinations) =
  if
    list.mem("", destinations)
  then
    failwith(
      "Invalid DAB EDI destinations: empty destination"
    )
  end
  list.map(fun (destination) -> "--edi=#{destination}", destinations)
end

let dab_no_socket =
  {
    address = "",
    port = "",
    connection = "",
    tcp_state = (null : string?),
    metrics = null
  }

# ODR-AudioEnc only connects over IPv4, so a peer is always address:port. The
# socket cookie (sk) identifies a connection; ports and addresses can return.
def dab_parse_encoder_sockets(ss_output) =
  def parse(line) =
    let [state, _, queue, _, peer, ..._] = r/ +/.split(line)
    let [address, port] = r/:/.split(peer)
    let cookie = r/ sk:(\S+)/.exec(line)
    def counter(pattern) =
      int_of_string(list.assoc(default="0", 1, pattern.exec(line)))
    end
    {
      address = address,
      port = port,
      connection = cookie[1],
      tcp_state = null(state),
      metrics =
        if
          state == "ESTAB"
        then
          {
            bytes_sent = counter(r/ bytes_sent:(\d+)/),
            bytes_acked = counter(r/ bytes_acked:(\d+)/),
            send_queue_bytes = int_of_string(queue),
            unacked_segments = counter(r/ unacked:(\d+)/),
            retransmissions = counter(r/ retrans:\d+\/(\d+)/)
          }
        else
          null
        end
    }
  end
  list.map(parse, list.filter(r/"odr-audioenc"/.test, r/\n/.split(ss_output)))
end

# With --foreground, timeout reaps ss itself; Liquidsoap runs as PID 1 and would
# leave a zombie.
def dab_read_encoder_sockets(
  ~command="exec timeout --foreground -s KILL 4 ss -teinpHO"
) =
  # A child that exits before Liquidsoap has closed its stdin makes process.run
  # fail, so the shell waits for that first.
  let result =
    process.run(
      "read -r _; #{command}"
    )
  if
    result.status != "exit" or result.status.code != 0
  then
    failwith(
      "ss: #{result.status} #{result.status.code} #{string.trim(result.stderr)}"
    )
  end
  dab_parse_encoder_sockets(result.stdout)
end

def dab_destination_record(
  ~conn=dab_no_socket,
  ~ack_age=null,
  ~failure=null,
  destination,
  status
) =
  {
    destination = destination,
    status = status,
    tcp_state = conn.tcp_state,
    ack_age_seconds = (ack_age : int?),
    bytes_sent = conn.metrics?.bytes_sent,
    bytes_acked = conn.metrics?.bytes_acked,
    send_queue_bytes = conn.metrics?.send_queue_bytes,
    unacked_segments = conn.metrics?.unacked_segments,
    retransmissions = conn.metrics?.retransmissions,
    error = (failure : string?)
  }
end

# Keep configured destinations visible when metrics are unavailable.
def dab_configured_destinations(~failure=null, status) =
  list.map(
    fun (destination) ->
      dab_destination_record(failure=failure, destination, status),
    dab_urls
  )
end

# The port identifies a destination. Destinations that share a port also need
# their address, but only for a connection that belongs to none of them yet,
# because a name lookup can block or fail while audio flows.
def dab_find_socket(sockets, destination, hostname, port, shared_port) =
  let sockets = list.filter(fun (conn) -> conn.port == port, sockets)
  let owners =
    list.map(
      fun ((owner, progress)) -> (progress.connection, owner),
      dab_ack_progress()
    )
  def owned_by(owner) =
    list.filter(
      fun (conn) -> list.assoc(default="", conn.connection, owners) == owner,
      sockets
    )
  end
  let known = shared_port ? owned_by(destination) : sockets
  let unowned = owned_by("")
  let sockets =
    if
      list.is_empty(known) and not list.is_empty(unowned)
    then
      let addresses = host.of_name(hostname)?.addresses ?? []
      let ips = list.map(fun (ip) -> ip.to_string(), addresses)
      list.filter(fun (conn) -> list.mem(conn.address, ips), unowned)
    else
      known
    end
  list.find(
    default=list.hd(default=dab_no_socket, sockets),
    fun (conn) -> null.defined(conn.metrics),
    sockets
  )
end

def dab_check_tcp_destination(now, conn, destination) =
  let metrics = conn.metrics
  let connected = null.defined(metrics)
  let connection = connected ? conn.connection : ""
  let sent = metrics?.bytes_sent ?? 0
  let acked = metrics?.bytes_acked ?? 0
  let initial = {connection = connection, acked = 0, since = now}
  let history = dab_ack_progress()
  let previous = list.assoc(default=initial, destination, history)

  let reconnected = connected and previous.connection != connection
  let previous =
    if previous.since > now or reconnected then initial else previous end

  # The handshake alone already counts as one acknowledged byte.
  let advanced = sent > 0 and acked > max(1, previous.acked)
  let progress = advanced ? {...initial, acked = acked} : previous
  dab_ack_progress :=
    [(destination, progress), ...list.assoc.remove(destination, history)]

  let age = now - progress.since
  let proven = progress.acked > 0
  let in_startup = connected ? not proven : (progress.connection == "")
  let (status, failure) =
    if
      in_startup and age <= DAB_ACK_STARTUP_GRACE_SECONDS
    then
      ("starting", null)
    elsif
      not connected
    then
      (
        "down",
        null.defined(conn.tcp_state) ? "tcp_not_established" : "no_socket"
      )
    elsif
      proven and age <= DAB_ACK_WARN_SECONDS
    then
      ("ok", null)
    else
      (age <= DAB_ACK_DOWN_SECONDS ? "degraded" : "down", "ack_stalled")
    end
  dab_destination_record(
    conn=conn,
    ack_age=connected ? null(age) : null,
    failure=failure,
    destination,
    status
  )
end

def dab_check_destinations(now, sockets, destinations) =
  def parse(destination) =
    let parts = r/^tcp:\/\/(.+):(\d{1,5})$/.exec(destination)
    (destination, parts[1], parts[2])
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
      let conn =
        dab_find_socket(sockets, destination, hostname, port, shared_port)
      dab_check_tcp_destination(now, conn, destination)
    end
  end
  list.map(check, targets)
end

# Unmonitored destinations do not count towards the overall status.
def dab_overall_status(destinations) =
  let statuses =
    list.filter_map(
      fun (d) -> d.status != "unmonitored" ? d.status : null,
      destinations
    )
  let first = list.hd(default="unmonitored", statuses)
  list.for_all(fun (status) -> status == first, statuses) ? first : "degraded"
end

def dab_destination_problems(destinations) =
  string.concat(
    separator="; ",
    list.filter_map(
      fun (d) ->
        null.defined(d.error)
          ? "#{d.destination} #{d.status} (#{d.error})"
          : null,
      destinations
    )
  )
end

# Aggregate failure details are log-only.
def dab_set_ack_status(~failure=null, ~detail=null, destinations) =
  let status = dab_overall_status(destinations)

  # Log details only when health changes.
  let previous = dab_ack_status()
  let problems = dab_destination_problems(destinations)
  if
    status != previous.status
    or problems != dab_destination_problems(previous.destinations)
  then
    let message = detail ?? problems
    let reason =
      message == ""
        ? ""
        : " (#{message})"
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

def dab_ack_monitor_tick(~read_sockets={dab_read_encoder_sockets()}) =
  if
    dab_ack_monitor_running()
  then
    try
      dab_set_ack_status(
        dab_check_destinations(int_of_float(time()), read_sockets(), dab_urls)
      )
    catch err do
      if
        dab_ack_monitor_running()
      then
        let failure = "monitor_failed"
        dab_set_ack_status(
          failure=failure,
          detail="#{err.kind}: #{err.message}",
          dab_configured_destinations(failure=failure, "down")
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
    let edi_args = dab_edi_args(dab_urls)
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
      dab_set_ack_status(dab_configured_destinations("starting"))
      thread.run(
        fast=false,
        delay=1.0,
        every=max(0.25, DAB_ACK_POLL_SECONDS),
        {dab_ack_monitor_tick()}
      )
    else
      dab_set_ack_status(dab_configured_destinations("unmonitored"))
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
