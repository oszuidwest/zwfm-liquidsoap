# Load studio health with minimal configuration.
# Coarse frames keep the closed-loop drift simulation fast.
settings.frame.duration := 0.1
let SRT_PASSPHRASE = "test-passphrase"
let SILENCE_SWITCH_SECONDS = 15.0
let AUDIO_VALID_SECONDS = 15.0
let SILENCE_THRESHOLD = -40.0

%include "../conf/lib/10_logging.liq"
%include "../conf/lib/20_state.liq"
%include "../conf/lib/30_silence.liq"
%include "../conf/lib/41_source_studio.liq"

assert(null.get(studio_level_dbfs(true, 1.0)) == 0.0)
assert(null.get(studio_level_dbfs(true, 0.1)) == -20.0)
assert(null.get(studio_level_dbfs(true, 0.0)) == studio_level_floor_dbfs)
assert(null.get(studio_level_dbfs(true, 0.0000001)) == studio_level_floor_dbfs)
assert(not null.defined(studio_level_dbfs(false, 1.0)))

let with_statistics =
  studio_srt_connection(
    input_id="studio_a",
    "192.0.2.1",
    fun () ->
      {
        msRcvTsbPdDelay = 2000,
        msRcvBuf = 1876,
        msRTT = 20.5,
        pktRcvDropTotal = 0
      }
  )
assert(null.get(with_statistics.latency_ms) == 2000)
assert(null.get(with_statistics.rtt_ms) == 20.5)
assert(not null.defined(with_statistics.statistics_error))

# Statistics failures preserve the connection record.
let without_statistics =
  studio_srt_connection(
    input_id="studio_a",
    "192.0.2.1",
    fun () ->
      error.raise(
        error.not_found,
        "socket closed"
      )
  )
assert(without_statistics.peer == "192.0.2.1")
assert(not null.defined(without_statistics.latency_ms))
assert(not null.defined(without_statistics.dropped_packets_total))
assert(
  null.get(without_statistics.statistics_error) == "statistics_unavailable"
)

# Disconnection outranks silence, silence outranks buffer readiness.
def assert_health(health, expected_status, expected_error) =
  assert(health.status == expected_status)
  assert(health.error == expected_error)
end
assert_health(
  studio_input_health(connected=false, silent=true, ready=false),
  "down",
  "disconnected"
)
assert_health(
  studio_input_health(connected=true, silent=true, ready=false),
  "degraded",
  "silent"
)
assert_health(
  studio_input_health(connected=true, silent=false, ready=false),
  "starting",
  null
)
assert_health(
  studio_input_health(connected=true, silent=false, ready=true),
  "ok",
  null
)

def simulate_drift(drift, seconds, ~start=1.2) =
  let controller = studio_drift_controller(target=1.0)
  let dt = settings.frame.duration()
  let level = ref(start)
  let overshoot = ref(0.0)
  def step(_) =
    controller.update(level())
    level := level() + dt * (1.0 + drift) - dt / controller.ratio()
    overshoot :=
      max(overshoot(), (1.0 - level()) * (start - 1.0) / abs(start - 1.0))
  end
  list.iter(step, list.init(int_of_float(seconds / dt), fun (i) -> i))
  (level(), controller.correction_ppm(), overshoot())
end
def assert_settles(drift_ppm, ~start=1.2) =
  let (level, correction_ppm, overshoot) =
    simulate_drift(drift_ppm / 1000000.0, 3000.0, start=start)
  assert(abs(level - 1.0) < 0.002)
  assert(abs(correction_ppm - drift_ppm) < 2.0)

  # Slewing at the bound does not wind up the integral.
  assert(overshoot < 0.01)
end
assert_settles(208.0)
assert_settles(-16.0)
assert_settles(0.0)
assert_settles(-208.0, start=0.7)
assert_settles(16.0, start=0.7)

let (_, saturated_ppm, _) = simulate_drift(0.002, 60.0)
assert(saturated_ppm == studio_drift_max_ratio * 1000000.0)

let at_target = studio_drift_controller(target=1.0)
at_target.update(1.0)
assert(at_target.ratio() != 1.0)

shutdown()
