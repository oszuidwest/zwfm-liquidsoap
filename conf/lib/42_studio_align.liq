# Newest-first envelopes at 20 ms/frame. Sample across 20 s of programme,
# leaving 50 frames at either end for the +/-1 s lag search.
let studio_align_frames = 1100

def studio_align_measure(pairs) =
  # n frames of A spread over 20 s, each with the 101 frames of B it can match.
  def anchors(n) =
    let block = 1000 / n
    def anchor(i) =
      # Stagger the sample within each block.
      let start = block * i + 3 * i mod block
      let window = list.slice(offset=start, length=101, pairs)
      (fst(list.nth(window, 50)), window)
    end
    (list.init(n, anchor), float(n))
  end
  def score((anchors, n), k) =
    thread.pause(0.01)
    def moments((x, window), _, (sx, sy, xx, yy, xy)) =
      let (_, y) = list.nth(window, k)
      (sx + x, sy + y, xx + x * x, yy + y * y, xy + x * y)
    end
    let (sx, sy, xx, yy, xy) = list.ind(anchors, (0., 0., 0., 0., 0.), moments)
    let vx = xx - sx * sx / n
    let vy = yy - sy * sy / n

    # A nearly constant copy can correlate perfectly; require a standard
    # deviation above 10% of the mean.
    vx > 0.01 * sx * sx / n and vy > 0.01 * sy * sy / n
      ? (xy - sx * sy / n) / sqrt(vx * vy)
      : 0.
  end

  # Score every lag on a sparse sample, so a narrow peak cannot fall between
  # search points, then refine around the winner on a dense one.
  let sparse = anchors(40)
  let scores = list.init(101, fun (k) -> (score(sparse, k), k))
  let (top, k) = list.fold(max, (-1., 0), scores)

  # Repeated phrases or a peak at the search limit can hide a larger offset.
  let rival = fun ((c, j)) -> abs(k - j) > 10 and c > top - 0.06
  if
    k < 4 or k > 96 or list.exists(rival, scores)
  then
    null
  else
    let dense = anchors(125)
    let fine = list.init(7, fun (i) -> (score(dense, k - 3 + i), i))
    let (best, i) =
      list.fold(max, (-1., 0), list.slice(offset=1, length=5, fine))
    let left = fst(list.nth(fine, i - 1))
    let right = fst(list.nth(fine, i + 1))

    # A plateau or a slope at the refine edge has no peak to interpolate.
    if
      best < 0.8 or best <= left or best <= right
    then
      null
    else
      let fraction = (right - left) / (2. * (2. * best - left - right))
      (float(53 - k - i) - fraction) * settings.frame.duration()
    end
  end
end

# After A comes back, B stays on air until a measurement window that starts
# after A's return finds the two in line, for at most 2 minutes. Returns the
# tick A was last missing while B was on air, or -1 when nothing is held.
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
  let gap = ref(-1)
  let aligned = ref(-1)
  let moved = ref(-1)

  # Publish the tick and the immutable paired history in a single assignment.
  let history = ref((-2, []))
  def collect() =
    let now = tick()
    let (previous, pairs) = history()
    let ready = a.is_ready() and b.is_ready()
    if not ready or now != previous + 1 then gap := now end
    let values =
      if
        ready and not a.drift.moving() and not b.drift.moving()
      then
        # Peek both cached frames in this tick, regardless of drain output order.
        a.generate_frame()
        b.generate_frame()

        # Trim once per block so the streaming callback normally only prepends.
        let tail =
          now / studio_align_frames != previous / studio_align_frames
            ? list.slice(length=studio_align_frames, pairs)
            : pairs
        list.add((a.rms(), b.rms()), tail)
      else
        []
      end

    # Peeking can trim or move A, so a window counts only if nothing changed
    # since it began. A recovery at a bound can step A without moving().
    if a.drift.stepped() then moved := now end
    let changed = max(max(gap(), moved()), max(a.changed(), b.changed()))
    radio.held :=
      studio_hold(
        radio.held(),
        now=now,
        on_b=radio.active_source() == "studio_b",
        a_ready=a.is_ready(),
        aligned=aligned() > changed ? aligned() : -1
      )
    history := (now, values)
  end
  radio.on_frame(synchronous=true, before=false, collect)

  # Measure each window of clean history once.
  let measured = ref(-1)
  def measure() =
    let (last, pairs) = history()
    let first = last - studio_align_frames + 1
    def fresh() =
      max(gap(), max(a.changed(), b.changed())) < first
      and tick() <= fst(history()) + 1
    end
    if
      list.length(pairs) >= studio_align_frames
      and first > measured()
      and fresh()
    then
      measured := last
      let lag = studio_align_measure(pairs)
      log(
        label="align",
        "on_air=#{radio.active_source()} measured_offset_s=#{lag}"
      )
      if
        null.defined(lag) and abs(null.get(lag)) < 0.002
      then
        aligned := first
      end
      if
        null.defined(lag) and abs(null.get(lag)) >= 0.002
      then
        a.drift.shift(null.get(lag), fresh)
        b.drift.shift(0. - null.get(lag), fresh)
      end
    end
  end
  thread.run(fast=false, every=5., measure)
end
