# Three seconds of programme plus a second at each end for the lag search.
let studio_align_frames = 250

def studio_align_measure(~margin=50, pairs) =
  let width = 2 * margin + 1
  let count = studio_align_frames - 100
  let n = float(count)
  def anchor(i) =
    let window = list.slice(offset=i, length=width, pairs)
    (fst(list.nth(window, margin)), window)
  end
  let anchors = list.init(count, anchor)
  def score(k) =
    # Give the audio thread time between lags.
    thread.pause(0.005)
    def moments((x, window), _, (sx, sy, xx, yy, xy)) =
      let (_, y) = list.nth(window, k)
      (sx + x, sy + y, xx + x * x, yy + y * y, xy + x * y)
    end
    let (sx, sy, xx, yy, xy) = list.ind(anchors, (0., 0., 0., 0., 0.), moments)
    let vx = xx - sx * sx / n
    let vy = yy - sy * sy / n

    let min_variance = 0.08 * 0.08 # Nearly constant levels can correlate perfectly.
    vx > min_variance * sx * sx / n and vy > min_variance * sy * sy / n
      ? (xy - sx * sy / n) / sqrt(vx * vy)
      : 0.
  end

  let scores = list.init(width, fun (k) -> (score(k), k))
  let (best, k) = list.fold(max, (-1., 0), scores)

  # A repeated phrase or an edge peak can hide a larger delay.
  let minimum = margin == 50 ? 0.8 : 0.9
  let rival = fun ((c, j)) -> abs(k - j) > 10 and c > best - 0.06
  if
    best < minimum or k < 4 or k > width - 5 or list.exists(rival, scores)
  then
    null
  else
    let left = fst(list.nth(scores, k - 1))
    let right = fst(list.nth(scores, k + 1))

    # Test the triangular peak between samples to allow half-frame offsets.
    if
      best <= max(left, right)
      or left == 0.
      or right == 0.
      or best + abs(right - left) / 2. < 0.925
    then
      null
    else
      let fraction = (right - left) / (2. * (best - min(left, right)))
      let lag = (float(margin - k) - fraction) * settings.frame.duration()

      # A shallow, noisy peak cannot confirm a near-zero offset.
      let uncertain = 8. * (1. - best) > best - min(left, right)
      if abs(lag) < 0.001 and uncertain then null else lag end
    end
  end
end

# Count from the last missing A frame. Rejected windows cannot extend the hold.
def studio_hold(held, ~now, ~on_b, ~a_ready, ~aligned) =
  let done =
    aligned > held or now - held >= int(120. / settings.frame.duration())
  if not on_b then -1 elsif not a_ready then now else done ? -1 : held end
end

def align_studio_inputs(a, b, radio) =
  let tick = clock(radio.clock).ticks

  # Resolve this frame's switch selection even if a dummy drain runs first.
  a.drift.standby := {radio.is_ready() and radio.active_source() == "studio_b"}
  b.drift.standby := {radio.is_ready() and radio.active_source() == "studio_a"}
  let (gap, aligned, moved) = (ref(-1), ref(-1), ref(-1))
  let dt = settings.frame.duration()
  let (accepted, tried) = (ref(-1), ref(-1))
  let skew = ref(0.)
  let baseline = ref((-1, 0., null))
  let travel = {a.drift.travel() - b.drift.travel()}
  let expected = ref(0.)
  let changed = {max(gap(), max(a.changed(), b.changed()))}

  # Use independent fill control if the programmes stop matching.
  let since = fun (t) -> float(tick() - t) * dt
  let idle = {since(max(gap(), accepted()))}
  let recent = {idle() < 88.}
  a.drift.follow := {recent() ? b.drift.rate() + skew() : null}
  b.drift.follow := {recent() ? a.drift.rate() - skew() : null}

  let history = ref((-2, []))
  def collect() =
    let now = tick()
    let (previous, pairs) = history()
    let ready =
      a.is_ready() and b.is_ready() and radio.active_source() != "fallback"
    if not ready or now != previous + 1 then gap := now end
    let values =
      if
        ready and not a.drift.moving() and not b.drift.moving()
      then
        # Trim once per block so the streaming callback normally only prepends.
        let tail =
          now / studio_align_frames != previous / studio_align_frames
            ? list.slice(length=studio_align_frames, pairs)
            : pairs
        list.add((a.rms(), b.rms()), tail)
      else
        []
      end

    # A final step can finish during the peek.
    if a.drift.stepped() or b.drift.stepped() then moved := now end
    radio.held :=
      studio_hold(
        radio.held(),
        now=now,
        on_b=radio.active_source() == "studio_b",
        a_ready=a.is_ready(),
        aligned=aligned() > max(moved(), changed()) ? aligned() : -1
      )
    history := (now, values)
  end
  radio.on_frame(synchronous=true, before=false, collect)

  def measure() =
    let (last, pairs) = history()
    let (start, offset, stable) = baseline()

    # Confirm moves promptly. One skew estimate can be noisy.
    let fast =
      recent() and (stable != true or start <= changed() or idle() >= 25.)
    let verify = aligned() < moved() and since(moved()) < 25.
    let due = radio.held() >= 0 or fast or since(tried()) >= 25.

    # Only narrow the search if the last shift fit inside the buffer bounds.
    let known =
      accepted() > changed() and recent() and abs(expected() - travel()) < 0.02
    let margin = known ? 15 : 50
    let frames = studio_align_frames - 100 + 2 * margin
    let first = last - frames + 1
    let fresh = {changed() < first and tick() <= fst(history()) + 1}
    if
      list.length(pairs) >= frames
      and first > max(accepted(), moved())
      and fresh()
      and (due or (known and verify))
    then
      tried := tick()
      let lag = studio_align_measure(margin=margin, pairs)
      log(
        label="align",
        "on_air=#{radio.active_source()} measured_offset_s=#{lag}"
      )
      let tracked = not known or recent()
      if
        null.defined(lag) and tracked and fresh() and moved() < first
      then
        let d = null.get(lag)

        # Undo deliberate moves and learn skew only across long clean intervals.
        let unshifted = d + travel()
        let mid = (first + last) / 2
        let elapsed = dt * float(mid - start)
        if
          start <= changed() or not recent()
        then
          baseline := (mid, unshifted, null)
        elsif
          elapsed >= 30.
        then
          let delta = (unshifted - offset) / elapsed
          skew := max(-0.001, min(0.001, skew() - delta))
          baseline := (mid, unshifted, stable != null and abs(delta) < 4e-5)
        end
        accepted := tick()
        expected := unshifted
        if
          known and abs(d) < 0.001
        then
          aligned := first

          # Refresh the standby target so trim and recovery don't undo alignment.
          a.drift.shift(0., fresh)
          b.drift.shift(0., fresh)
        else
          a.drift.shift(d, fresh)
          b.drift.shift(0. - d, fresh)
        end
      end
    end
  end
  thread.run(fast=false, every=0.5, measure)
end
