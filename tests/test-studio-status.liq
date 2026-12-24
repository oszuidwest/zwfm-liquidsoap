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
  if
    i == 56
  then
    assert(recovering.moving())
    recovering.shift(0.5, {true})
  end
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

def observe(checks) =
  getter.get(collect())
  if list.mem(tick(), checks) then getter.get(measure()) end
end

def studio(level, ~ready={true}, ~changed={0}) =
  {
    drift = studio_drift_controller(target=1.),
    changed = changed,
    is_ready = ready,
    rms =
      {
        let v = level()
        ((v, v), (v, v))
      }
  }
end

# At 100 ms per frame, B lags by 400 ms, then by 0.5 ms on confirmation.
# A returns after tick 100. A change to B just after collection invalidates
# its older margin at 151. Checks at 200 and 225 use disjoint A samples.
let pulses = fun (ticks) -> if list.mem(tick(), ticks) then 1. else 0. end
let shared = {pulses([280, 310, 340, 370, 640, 830, 1040])}
let a =
  studio(
    ready={tick() > 100 and tick() != 1500},
    {
      shared() + pulses([110, 160, 190, 1122, 1232, 1342, 1510, 1560]) +
        3. * pulses([1501])
    }
  )
let b =
  studio(
    changed={tick() > 100 ? 100 : 0},
    {
      shared() + pulses([114, 164, 194, 1120, 1230, 1340, 1512, 1562]) +
        0.02 * pulses([371]) +
        0.114 * pulses([831])
    }
  )
align_studio_inputs(a, b, radio)
for i = 1 to 381 do
  tick := i
  a.drift.update(a.drift.target())
  b.drift.update(1.)
  observe([151, 200, 225, 295, 320, 350, 380])
  if i == 200 then assert(not a.drift.moving()) end
  if i == 225 then assert(a.drift.moving() and a.drift.travel() == 0.) end
  if i <= 380 then assert(radio.held() >= 0) end

end
assert(radio.held() < 0 and abs(a.drift.travel() - 0.4) < 0.001)
live := "studio_a"
a.drift.update(1.4)
b.drift.update(1.)

# The 20 s floor adds about 25 ppm, excluding the deliberate move.
assert(a.drift.correction_ppm() == 500.)
assert(abs(b.drift.correction_ppm() - 525.) < 1.)

# Compress the drain 20x and let the fill filter settle before follow expires.
# One false match just above 3 ms at tick 880 moves nothing and teaches nothing.
let rate = ref(0.)
for i = 1 to 700 do
  tick := 381 + i
  b.drift.update(max(0.6, 1. - float(i) * 0.001))
  if tick() == 880 then rate := b.drift.correction_ppm() end
  if tick() > 880 then assert(abs(b.drift.correction_ppm() - rate()) < 1.) end
  observe([681, 880, 1081])

end
assert(b.drift.travel() == 0. and abs(b.drift.target() - 0.6) < 0.01)

# A 200 ms jump moves B after three readings and never changes the clock rate.
for i = 1082 to 1440 do
  tick := i
  b.drift.update(b.drift.target())
  observe([1190, 1300, 1410])
  if i == 1300 then assert(not b.drift.moving()) end

end
assert(abs(b.drift.travel() - 0.2) < 0.001)
assert(abs(b.drift.correction_ppm() - rate()) < 1.)

# The partly filled first frame of a returning A never joins a window.
live := "studio_b"
for i = 1441 to 1620 do
  tick := i
  a.drift.update(a.drift.target())
  observe([1570, 1620])

end
assert(a.drift.moving())

# False matches of about 4, -4, -4 and -200 ms never add up to three votes.
# After 88 s without an accepted match, a pending jump needs prompt retries.
# At 100 ms per frame the last two checks are 5 s apart, below the 8 s poll.
live := "studio_a"
let idle_a =
  studio(
    {pulses([240, 310, 360, 410, 900, 1010, 1060]) + 0.15 * pulses([311, 361])}
  )
let idle_b =
  studio({pulses([240, 310, 360, 408, 898, 1008, 1058]) + 0.15 * pulses([241])})
align_studio_inputs(idle_a, idle_b, radio)
for i = 1 to 1100 do
  tick := i
  observe([300, 350, 400, 450, 900, 1000, 1050, 1100])
  if i <= 1050 then assert(not idle_b.drift.moving()) end

end
assert(idle_b.drift.moving())
shutdown()
