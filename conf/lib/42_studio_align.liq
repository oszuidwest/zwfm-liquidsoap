# Three seconds of programme plus a second at each end for the lag search.
let studio_align_frames = 250

# Run the correlation in-process, outside the audio callback.
let studio_align_db = sqlite(":memory:")

# Newest pair first, each with (whole, late half) RMS per channel for A (a..d)
# and B (e..h). Lags k and the window of n levels count half frames.
let studio_align_query =
  "
  with frame as materialized (
    select key as i,
      value ->> '$[0][0][0]' as a, value ->> '$[0][0][1]' as b,
      value ->> '$[0][1][0]' as c, value ->> '$[0][1][1]' as d,
      value ->> '$[1][0][0]' as e, value ->> '$[1][0][1]' as f,
      value ->> '$[1][1][0]' as g, value ->> '$[1][1][1]' as h
    from json_each($(pairs))
  ),
  -- Early halves follow from whole and late. Two halves make a 20 ms level.
  half as (
    select 2 * i as i, c + d as x, g + h as y from frame
    union all
    select 2 * i + 1,
      sqrt(max(0, 2 * a * a - c * c)) + sqrt(max(0, 2 * b * b - d * d)),
      sqrt(max(0, 2 * e * e - g * g)) + sqrt(max(0, 2 * f * f - h * h))
    from frame
  ),
  level as materialized (
    select i, x + lead(x) over w as x, y + lead(y) over w as y
    from half window w as (order by i)
  ),
  moment as (
    select a.i - b.i as k, sum(a.x) as sx, sum(b.y) as sy,
      $(n) * sum(a.x * a.x) as xx, $(n) * sum(b.y * b.y) as yy,
      $(n) * sum(a.x * b.y) as xy, count(a.x * b.y) as valid
    from level as a cross join level as b
    where a.i between $(m) and $(m) + $(n) - 1
      and b.i between a.i - $(m) and a.i + $(m)
    group by 1
  ),
  -- Nearly constant levels can correlate perfectly. Require 5% variation.
  score as materialized (
    select k, iif(
      valid = $(n) and min(xx / sx / sx, yy / sy / sy) > 1.0025,
      (xy - sx * sy) / sqrt((xx - sx * sx) * (yy - sy * sy)), 0.0
    ) as c
    from moment
  ),
  peak as (select c as best, k as p from score order by 1 desc, 2 limit 1)
  select best, p as k,
    total(c) filter (where k = p - 1) as left,
    total(c) filter (where k = p + 1) as right,
    ifnull(max(c) filter (where abs(k - p) > 20), 0.0) as rival
  from score, peak
  "

def studio_align_measure(~margin=50, pairs) =
  let m = 2 * margin
  let n = 2 * (list.length(pairs) - m) - 1
  let data = json.stringify(compact=true, json5=true, pairs)
  let query =
    studio_align_query %
      [("pairs", sqlite.escape(data)), ("m", string(m)), ("n", string(n))]
  let sqlite.query ([{best, k, left, right, rival}] :
    [{best: float, k: int, left: float, right: float, rival: float}]
  ) = studio_align_db.query(query)

  # Reject a poor match, an edge peak and a repeated phrase.
  let low = min(left, right)
  if
    best < 0.8
    or abs(k) > m - 4
    or rival > best - 0.06
    or best <= max(left, right)
    or low == 0.
    or best + abs(right - left) / 2. < 0.85
  then
    null
  else
    let fraction = (right - left) / (2. * (2. * best - left - right))
    let lag = (float(k) + fraction) * settings.frame.duration() / 2.

    # A shallow, noisy peak cannot confirm a near-zero offset.
    let uncertain = 6. * (1. - best) > best - low
    if abs(lag) < 0.001 and uncertain then null else lag end
  end
end

# Count from the last missing A frame. Rejected windows cannot extend the hold.
def studio_hold(held, ~now, ~on_b, ~a_ready, ~aligned) =
  if
    not on_b
  then
    -1
  elsif
    not a_ready
  then
    now
  elsif
    aligned() > held or now - held >= int(120. / settings.frame.duration())
  then
    -1
  else
    held
  end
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
  let pending = ref((-1, 0., 0))
  let confirmed = ref((-1, -1, -1))
  let travel = {a.drift.travel() - b.drift.travel()}
  let expected = ref(0.)
  let changed = {max(gap(), max(a.changed(), b.changed()))}

  # Use independent fill control if the programmes stop matching.
  let since = fun (t) -> float(tick() - t) * dt
  let recent = {since(max(gap(), accepted())) < 88.}
  let learning = {since(changed()) < 40.}
  let current = fun (t) -> t > max(moved(), changed()) and since(t) < 24.
  a.drift.follow := {recent() ? b.drift.rate() + skew() : null}
  b.drift.follow := {recent() ? a.drift.rate() - skew() : null}

  let history = ref((-2, []))
  def collect() =
    let now = tick()
    let (previous, pairs) = history()
    let live = radio.active_source()
    let on_b = live == "studio_b"
    let ready = a.is_ready() and b.is_ready() and live != "fallback"

    # The first frame after a reconnect is only partly filled.
    if not ready or now != previous + 1 then gap := now + 1 end

    # Keep the levels of a playing B, so a returning A has a past to match.
    let values =
      if
        ((on_b and b.is_ready()) or ready) and now == previous + 1
      then
        # Trim once per block so the streaming callback normally only prepends.
        let tail =
          now mod studio_align_frames == 0
            ? list.slice(length=studio_align_frames, pairs)
            : pairs
        list.add((a.rms(), b.rms()), tail)
      else
        []
      end

    # Leave two frames for queued resampler output to clear.
    if a.drift.stepped() or b.drift.stepped() then moved := now + 2 end
    radio.held :=
      studio_hold(
        radio.held(),
        now=now,
        on_b=on_b,
        a_ready=a.is_ready(),
        aligned={current(aligned()) ? aligned() : -1}
      )
    history := (now, b.drift.stepped() ? [] : values)
  end
  radio.on_frame(synchronous=true, before=false, collect)

  def measure() =
    let (last, pairs) = history()
    let (seen, candidate, votes) = pending()
    let after = max(max(changed(), moved()), max(accepted(), seen))
    let known = accepted() > changed() and recent()
    let held = radio.held() >= 0
    let retry = tried() > after
    let voting = seen > accepted() and current(seen)
    let due =
      held
      or learning()
      or since(tried()) >= 8.
      or (recent() and accepted() < max(tried(), moved()))
      or voting

    # Search margin, least and most compared frames, seconds before a retry.
    # Four bins of edge protection leave 460 ms to find A, 40 ms to verify it.
    let wide = retry and last - after >= studio_align_frames
    let (margin, least, most, pause) =
      if
        wide
      then
        (50, 150, 150, 2.)
      elsif
        not known
      then
        (25, 25, 150, held ? 0.4 : 2.)
      elsif
        held
      then
        (4, 20, 40, 0.4)
      else
        (15, 75, 75, 2.)
      end
    let side = held ? margin : 0
    let available = last - max(after - side, b.changed()) - 2 * margin
    let frames = min(most, available) + 2 * margin

    # Only B may predate the last move or gap on A. Check both ends again
    # on delivery, including changes made during the meter peek.
    let first = last - frames + 1 + side
    def fresh() =
      changed() < first
      and b.changed() < first - side
      and tick() <= fst(history()) + 1
    end
    if
      due
      and available >= least
      and fresh()
      and list.length(pairs) >= frames
      and (not retry or since(tried()) >= pause)
    then
      tried := tick()
      let lag =
        try
          studio_align_measure(margin=margin, list.slice(length=frames, pairs))
        catch err do
          log(
            label="align",
            level=2,
            "Measurement failed: #{err.kind}"
          )
          null
        end
      log(
        label="align",
        "on_air=#{radio.active_source()} measured_offset_s=#{lag}"
      )
      if
        null.defined(lag) and since(last) < 0.25 and fresh() and moved() < first
      then
        let d = null.get(lag)
        let jump = abs(d) > 0.003
        let close = not wide and abs(d) < 0.001
        let (oldest, middle, newest) = confirmed()
        confirmed := close ? (middle, newest, first) : (-1, -1, -1)

        # Large moves need two agreeing readings on A's return, three
        # while tracking. Never learn a clock rate from a jump.
        let agrees =
          voting
          and d * candidate > 0.
          and abs(d - candidate) <= 0.005 + 0.002 * since(seen)
        let votes = agrees ? votes + 1 : 1
        if
          jump and votes < (held and not known ? 2 : 3)
        then
          # Only the B search margin extends beyond the compared A samples.
          pending := (last - margin, d, votes)
        else
          let unshifted = d + travel()
          if
            known and not jump
          then
            let span = max(learning() ? 20. : 30., since(accepted()))
            let delta = (unshifted - expected()) / span
            skew := max(-0.001, min(0.001, skew() - delta))
          end
          expected := unshifted

          # Hand back after four fresh checks within 200 frames. Until then
          # the next one may reuse the margin of this one.
          let release = close and current(oldest) and tick() - oldest < 200
          if release then aligned := first end
          let confirming = held and close and not release
          accepted := confirming ? last - margin : tick()

          # A zero shift refreshes the standby target.
          let shift = close ? 0. : d
          a.drift.shift(shift, fresh)
          b.drift.shift(0. - shift, fresh)
        end
      end
    end
  end

  # Only a waiting A needs quick checks.
  thread.run(fast=false, every={radio.held() >= 0 ? 0.1 : 0.5}, measure)
end
