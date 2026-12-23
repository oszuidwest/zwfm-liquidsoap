%include "../conf/lib/42_studio_align.liq"

def envelope(t) =
  abs(sin(t * 1.3) + 0.7 * sin(t * 3.1 + 1.0) + 0.4 * sin(t * 7.9 + 2.0))
end
def measure(b=envelope, ~a=envelope, ~offset=0.) =
  def sample(i) =
    let t = -float(i) * settings.frame.duration()
    let meter = fun (v) -> ((v, v), (v, v))
    (meter(a(t)), meter(b(t - offset)))
  end
  studio_align_measure(list.init(studio_align_frames, sample))
end

def check(s) =
  assert(abs(null.get(measure(offset=s)) - s) < 0.003)
end
list.iter(check, [0., 0.047, -0.250, 0.733])

# Sparse samples can bias the interpolated peak even on identical audio.
let fast = fun (t) -> envelope(10. * t)
assert(abs(null.get(measure(a=fast, fast))) < 0.0005)
assert(measure(fun (t) -> envelope(t) + 0.1 * (1. + sin(100. * t))) == null)
assert(measure(fun (t) -> abs(sin(1.31 * t) + 0.21 * cos(6.7 * t))) == null)
assert(measure(offset=0.3, fun (t) -> 0.5 + 0.001 * envelope(t)) == null)
list.iter(fun (s) -> assert(measure(offset=s) == null), [-1.01, 1.01, 3.])

def periodic(t) =
  1. + 0.7 * sin(t * 2. * 3.14159265359 / 0.8)
end
assert(measure(periodic, a=periodic, offset=1.42) == null)
def beat(t) =
  if sin(t * 2. * 3.14159265359 / 0.4) >= 0. then 0.75 else 0.25 end
end
assert(measure(a=beat, beat) == null)

# The late pulses coincide on opposite channels. B's early pulse at
# half amplitude moves the peak one quarter of a half-frame.
def halves(i) =
  let v = i == 37 ? 1. : 0.
  let whole = v * sqrt(0.5)
  let a = ((0., whole), (0., v))
  let b = ((whole, whole / 2.), (v, 0.))
  (a, b)
end
let lag = null.get(studio_align_measure(margin=25, list.init(75, halves)))
assert(abs(lag + settings.frame.duration() / 8.) < 1e-6)

# B holds from A's last missing tick until a later window is aligned or 2 min.
def hold(held, now, ~on_b=true, ~a_ready=true, ~aligned=-1) =
  studio_hold(held, now=now, on_b=on_b, a_ready=a_ready, aligned={aligned})
end
assert(hold(10, 20, a_ready=false) == 20)
assert(hold(10, 20, aligned=10) == 10)
assert(hold(10, 20, aligned=11) == -1)
assert(hold(10, 6009) == 10 and hold(10, 6010) == -1)
assert(hold(10, 20, on_b=false, a_ready=false) == -1)
shutdown()
