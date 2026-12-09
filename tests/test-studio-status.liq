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

# Closed loop: the level settles on the target from either side without
# overshoot, and the correction matches the drift.
def assert_settles(drift_ppm, ~start) =
  let controller = studio_drift_controller(target=1.0)
  let dt = settings.frame.duration()
  let level = ref(start)
  for _ = 1 to int_of_float(2000.0 / dt) do
    assert(
      level() > min(start, 1.0) - 0.01 and level() < max(start, 1.0) + 0.01
    )
    controller.update(level())
    level :=
      level() + dt * (1.0 + drift_ppm / 1000000.0) - dt / controller.ratio()

  end
  assert(abs(level() - 1.0) < 0.002)
  assert(abs(controller.correction_ppm() - drift_ppm) < 2.0)
end
assert_settles(208.0, start=1.2)
assert_settles(-208.0, start=0.7)

let controller = studio_drift_controller(target=1.0)
controller.update(1.0)
assert(controller.ratio() != 1.0)
controller.update(100.0)
assert(controller.correction_ppm() == studio_drift_max_ratio * 1000000.0)
let low = studio_drift_controller(target=1.0)
low.update(-100.0)
assert(low.correction_ppm() == -studio_drift_max_ratio * 1000000.0)

shutdown()
