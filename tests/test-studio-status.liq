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

def controller_at(level) =
  let controller = studio_drift_controller(target=1.0)
  controller.update(level)
  controller
end
assert(controller_at(-100.0).correction_ppm() == -500.0)
assert(controller_at(1.0).ratio() != 1.0)
assert(controller_at(100.0).correction_ppm() == 500.0)
assert(1. / controller_at(100.).ratio() <= 1.000500001)

# A role change freezes a shift at the delay already reached, and an input on
# air takes no new shift.
let drift = studio_drift_controller(target=1.)
drift.standby := {true}
drift.shift(-2., {true})
drift.update(1.)
let frozen = drift.target()
assert(frozen < 1. and drift.ratio() < 1.)
drift.standby := {false}
assert(abs(1. / drift.ratio() - 1.) < 0.000501)
drift.update(frozen)
drift.shift(-2., {true})
assert(drift.target() == frozen and not drift.moving())
drift.standby := {true}
drift.shift(-2., {true})
for i = 0 to 2600 do drift.update(drift.target())  end
assert(drift.target() == 0.5 and not drift.moving())

# Off air, a large fill error ramps back instead of waiting for the PI.
let recovering = studio_drift_controller(target=1.)
recovering.standby := {true}
let level = ref(0.4)
for i = 0 to 1200 do
  # A measured shift does not overwrite a recovery in progress.
  if i == 65 then recovering.shift(0.5, {true}) end
  recovering.update(level())
  level := level() + 0.1 - 0.1 / recovering.ratio()

end
assert(abs(level() - 1.) < 0.25 and recovering.target() == 1.)

# A drained input refills high while the input on air runs slow.
let returning = studio_drift_controller(target=1.)
for i = 1 to 10 do returning.update(1. - float(i) / 10.)  end
returning.standby := {true}
returning.follow := {-0.0003}
for _ = 1 to 260 do returning.update(1.06)  end
assert(abs(returning.correction_ppm() + 300.) < 0.1)
returning.shift(0.008, {true})
for _ = 1 to 10 do returning.update(1.068)  end
assert(abs(returning.target() - 1.068) < 0.012)
returning.standby := {false}
returning.update(1.068)
assert(returning.target() == 1. and returning.correction_ppm() == 500.)

# The outgoing studio can be aligned well above or below the live target.
def demoted(level) =
  let d = studio_drift_controller(target=1.)
  for _ = 1 to 500 do d.update(level)  end
  d.standby := {true}
  d.update(level)
  assert(abs(d.target() - level) < 0.005 and not d.moving())
end
list.iter(demoted, [0.6, 1.4])

# Drive the frame and measurement callbacks without threads or sleeps.
let tick = ref(0)
let clock = fun (_) -> {ticks = tick}
let collect = ref(fun () -> ())
let measure = ref(fun () -> ())
let thread.pause = fun (_) -> ()
let thread.run = fun (~fast, ~every, f) -> measure := f
%include "../conf/lib/42_studio_align.liq"

let live = ref("studio_b")
let radio =
  {
    clock = (),
    held = ref(0),
    active_source = {live()},
    is_ready = {true},
    on_frame = fun (~synchronous, ~before, f) -> collect := f
  }

# At 100 ms per frame, B lags by 400 ms, then by 0.5 ms on confirmation.
let pulse = fun (i) -> if tick() == i then 1. else 0. end
def studio(level) =
  {
    drift = studio_drift_controller(target=1.),
    changed = {0},
    is_ready = {true},
    rms = level
  }
end
let shared = {pulse(500) + pulse(800) + pulse(1200)}
let a = studio({pulse(120) + shared()})
let b = studio({pulse(124) + shared() + 0.01 * pulse(501)})
align_studio_inputs(a, b, radio)
for i = 1 to 601 do
  tick := i
  a.drift.update(a.drift.target())
  b.drift.update(1.)
  getter.get(collect())
  if i == 251 or i == 600 then getter.get(measure()) end
  if i == 600 then assert(radio.held() >= 0) end

end
assert(radio.held() < 0 and abs(a.drift.travel() - 0.4) < 0.001)
live := "studio_a"
a.drift.update(1.4)
b.drift.update(1.)

# The 38.4 s baseline adds about 13 ppm, excluding the deliberate move.
assert(a.drift.correction_ppm() == 500.)
assert(abs(b.drift.correction_ppm() - 513.) < 1.)

# Compress the drain 20x and let the fill filter settle before follow expires.
for i = 1 to 700 do
  tick := 601 + i
  b.drift.update(max(0.6, 1. - float(i) * 0.001))
  getter.get(collect())
  if i == 300 or i == 700 then getter.get(measure()) end

end
assert(b.drift.travel() == 0. and abs(b.drift.target() - 0.6) < 0.01)
shutdown()
