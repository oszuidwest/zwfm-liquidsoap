# Load the DAB helpers with minimal configuration.
let DAB_ACK_POLL_SECONDS = 1.0
let DAB_ACK_WARN_SECONDS = 4
let DAB_ACK_DOWN_SECONDS = 13
let DAB_ACK_STARTUP_GRACE_SECONDS = 3
let DAB_ACK_MONITOR_ENABLED = true
let DAB_BITRATE = ""
let DAB_EDI_DESTINATIONS =
  " tcp://192.0.2.10:9171 , udp://192.0.2.11:9172 "
let DAB_METADATA_SOCKET = ""
let DAB_METADATA_SIZE = ""

%include "../conf/lib/10_logging.liq"
%include "../conf/lib/20_state.liq"
%include "../conf/lib/61_output_dab.liq"

assert(
  dab_edi_args(dab_urls) ==
    ["--edi=tcp://192.0.2.10:9171", "--edi=udp://192.0.2.11:9172"]
)

def assert_invalid_destinations(destinations) =
  let rejected =
    try
      ignore(dab_edi_args(dab_destination_urls(destinations)))
      false
    catch _ do
      true
    end
  assert(rejected)
end

assert_invalid_destinations("tcp://one.example:9001,,tcp://two.example:9002")
assert_invalid_destinations("tcp://one.example:9001,")

# One line of `ss -tinpHO`.
def ss_line(
  ~state="ESTAB",
  ~peer="192.0.2.10:9171",
  ~local_port=41000,
  ~program="odr-audioenc",
  sent,
  acked
) =
  "#{state}   0      1745    10.0.0.2:#{local_port}   #{peer}  users:((\"#{
    program
  }\",pid=4242,fd=5)) cubic bytes_sent:#{sent} bytes_retrans:9 bytes_acked:#{
    acked
  } unacked:1 retrans:0/3 rcv_space:14480\n"
end

def check(~destinations=["tcp://192.0.2.10:9171"], now, ss_output) =
  dab_check_destinations(
    now,
    dab_parse_encoder_sockets(ss_output),
    destinations
  )
end

def assert_equal(actual, expected) =
  if
    actual != expected
  then
    failwith(
      "Expected #{expected}, got #{actual}"
    )
  end
end

def expect(now, line, status, state, age, failure) =
  let d = list.hd(check(now, line))
  assert_equal(
    (now, d.status, d.tcp_state, d.ack_age_seconds, d.error),
    (now, status, state, age, failure)
  )
end

# Exercise both sides of non-default thresholds. Sending alone buys no time.
let healthy = ss_line(100, 101)
let stuck = ss_line(150, 101)
expect(100, healthy, "ok", "ESTAB", 0, null)
expect(104, stuck, "ok", "ESTAB", 4, null)
expect(105, stuck, "degraded", "ESTAB", 5, "ack_stalled")
expect(113, stuck, "degraded", "ESTAB", 13, "ack_stalled")
expect(114, stuck, "down", "ESTAB", 14, "ack_stalled")
expect(115, ss_line(200, 201), "ok", "ESTAB", 0, null)
expect(116, "", "down", null, null, "no_socket")

# A lower counter on the same ports is a new connection.
expect(117, ss_line(100, 1), "starting", "ESTAB", 0, null)

# A new connection gets its own grace. The handshake byte is not data.
let handshake = ss_line(local_port=42000, 100, 1)
expect(200, handshake, "starting", "ESTAB", 0, null)
expect(203, handshake, "starting", "ESTAB", 3, null)
expect(203, "", "down", null, null, "no_socket")
expect(204, handshake, "degraded", "ESTAB", 4, "ack_stalled")
expect(214, handshake, "down", "ESTAB", 14, "ack_stalled")

# A different peer can reuse a local port. A clock step cannot give negative age.
expect(300, ss_line(local_port=42000, 200, 201), "ok", "ESTAB", 0, null)
let other = ss_line(peer="192.0.2.11:9171", local_port=42000, 200, 201)
expect(320, other, "ok", "ESTAB", 0, null)
expect(310, other, "ok", "ESTAB", 0, null)
expect(315, other, "degraded", "ESTAB", 5, "ack_stalled")

# Before the first connection, missing and half-open sockets share one grace.
dab_ack_progress := []
let pending = ss_line(state="SYN-SENT", 0, 0)
expect(400, "", "starting", null, null, null)
expect(403, pending, "starting", "SYN-SENT", null, null)
expect(404, pending, "down", "SYN-SENT", null, "tcp_not_established")

# ACKs alone cannot prove progress without bytes sent.
expect(408, ss_line(0, 2), "starting", "ESTAB", 0, null)

# Prefer the first established encoder socket, ignoring other processes.
expect(409, pending ^ healthy ^ handshake, "ok", "ESTAB", 0, null)
expect(410, ss_line(program="curl", 100, 101), "down", null, null, "no_socket")

def statuses(destinations, ss_output) =
  dab_ack_progress := []
  ignore(check(destinations=destinations, 0, ""))
  let records = check(destinations=destinations, 100, ss_output)
  (dab_overall_status(records), list.map(fun (d) -> d.status, records))
end

# Only an exact address matches a shared port, even when one IP ends in the other.
let shared = ["tcp://92.0.2.10:9171", "tcp://192.0.2.10:9171"]
assert(statuses(shared, healthy) == ("degraded", ["down", "ok"]))
let names = ["tcp://localhost:9171", "tcp://unknown.invalid:9171"]
let loopback = ss_line(peer="127.0.0.1:9171", 100, 101)
assert(statuses(names, loopback) == ("degraded", ["ok", "down"]))

# One connection never counts for two destinations.
let twice = ["tcp://localhost:9171", "tcp://127.0.0.1:9171"]
assert(statuses(twice, loopback) == ("degraded", ["ok", "down"]))
let second = ss_line(local_port=42000, peer="127.0.0.1:9171", 0, 1)
assert(statuses(twice, loopback ^ second) == ("degraded", ["ok", "starting"]))

# A known connection needs no lookup, so failing DNS cannot take it down.
let known =
  {connection = "10.0.0.2:41000>192.0.2.10:9171", acked = 1, since = 100}
dab_ack_progress := [(list.nth(names, 1), known)]
let kept =
  check(
    destinations=names,
    100,
    healthy ^ ss_line(peer="127.0.0.1:9171", 200, 201)
  )
assert_equal(
  list.map(fun (d) -> (d.status, d.bytes_sent), kept),
  [("ok", null(200)), ("ok", null(100))]
)

# Unique ports work without DNS. Mixed starting and ok is degraded.
let unique = ["tcp://a.invalid:9171", "tcp://b.invalid:9172"]
let starting = ss_line(peer="192.0.2.11:9172", 0, 1)
assert(statuses(unique, healthy ^ starting) == ("degraded", ["ok", "starting"]))
assert(statuses(unique, "") == ("down", ["down", "down"]))
let udp = "udp://192.0.2.10:9171"
assert(statuses([udp], "") == ("unmonitored", ["unmonitored"]))
assert(
  statuses([udp, "tcp://192.0.2.10:9171"], healthy) ==
    ("ok", ["unmonitored", "ok"])
)

let invalid =
  check(
    destinations=["tcp://192.0.2.10:99999", "tcp://192.0.2.10", "tcp://:9171"],
    100,
    healthy
  )
assert(
  list.for_all(
    fun (d) -> d.status == "down" and d.error == null("invalid_destination"),
    invalid
  )
)

# One destination without a socket, one stalled and one healthy.
let mixed =
  ["tcp://192.0.2.20:9175", "tcp://192.0.2.30:9177", "tcp://192.0.2.10:9171"]
let stalled = ss_line(peer="192.0.2.30:9177", 300, 200)
dab_ack_progress := []
ignore(check(destinations=mixed, 100, stalled))
let mixed_records = check(destinations=mixed, 107, stalled ^ healthy)
assert(list.length(dab_ack_progress()) == 3)

# Check the actual failed tick, including placeholders and public text.
dab_ack_monitor_running := true
dab_ack_progress := []
def tick(command) =
  dab_ack_monitor_tick(read_sockets={dab_read_encoder_sockets(command=command)})
end
tick("false")
assert(
  dab_status_text() ==
    "down: monitor_failed\ntcp://192.0.2.10:9171 down \
     monitor_failed\nudp://192.0.2.11:9172 down monitor_failed"
)

# Empty success, signal, recovery, then loss of a proven connection.
tick("true")
assert(dab_ack_status().status == "starting")
tick(
  "kill -9 $$"
)
assert(dab_ack_status().error == null("monitor_failed"))
let success =
  "printf '%s' '#{healthy}'"
tick(success)
assert(
  dab_ack_status().status == "ok" and not null.defined(dab_ack_status().error)
)
tick("false")
tick("true")
assert(list.hd(dab_ack_status().destinations).error == null("no_socket"))

# Shutdown interrupts a running check. Neither that check nor a later one counts.
tick(success)
def interrupted() =
  dab_ack_monitor_running := false
  error.raise(error.failure, "interrupted")
end
dab_ack_monitor_tick(read_sockets=interrupted)
tick("true")
assert(dab_ack_status().status == "ok")

# Per-destination errors leave the aggregate error null.
dab_set_ack_status(mixed_records)
assert(
  dab_destination_problems(mixed_records) ==
    "tcp://192.0.2.20:9175 down (no_socket); tcp://192.0.2.30:9177 degraded \
     (ack_stalled)"
)
assert(
  dab_status_text() ==
    "degraded\ntcp://192.0.2.20:9175 down no_socket\ntcp://192.0.2.30:9177 \
     degraded ack_stalled ack_age=7s bytes_sent=300 bytes_acked=200 \
     send_queue=1745 unacked=1 retrans=3\ntcp://192.0.2.10:9171 ok ack_age=0s \
     bytes_sent=100 bytes_acked=101 send_queue=1745 unacked=1 retrans=3"
)

# Encoder failures override ACK health during the hold period.
dab_encoder_error_at := time()
assert(
  string.contains(
    prefix="down: encoder_error\n",
    dab_status_text()
  )
)
dab_encoder_error_at := time() - dab_encoder_error_hold_seconds
assert(dab_health().status == "degraded")
assert(not null.defined(dab_health().error))

dab_set_ack_status(dab_configured_destinations("unmonitored"))
assert(
  dab_status_text() ==
    "unmonitored\ntcp://192.0.2.10:9171 unmonitored\nudp://192.0.2.11:9172 \
     unmonitored"
)

# The public schema: unavailable values are null, never absent.
assert_equal(
  json.stringify(compact=true, list.nth(mixed_records, 0)),
  '{"destination":"tcp://192.0.2.20:9175","status":"down","tcp_state":null,"ack_age_seconds":null,"bytes_sent":null,"bytes_acked":null,"send_queue_bytes":null,"unacked_segments":null,"retransmissions":null,"error":"no_socket"}'
)
assert_equal(
  json.stringify(compact=true, list.nth(mixed_records, 2)),
  '{"destination":"tcp://192.0.2.10:9171","status":"ok","tcp_state":"ESTAB","ack_age_seconds":0,"bytes_sent":100,"bytes_acked":101,"send_queue_bytes":1745,"unacked_segments":1,"retransmissions":3,"error":null}'
)

shutdown()
