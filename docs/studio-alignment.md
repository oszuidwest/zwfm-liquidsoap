# Studio alignment

The studios use separate connections and clocks. When they carry the same programme, Liquidsoap increases or decreases the delay of the standby studio to reduce jumps when switching. The code is in `conf/lib/41_source_studio.liq` (buffer and playback rate) and `conf/lib/42_studio_align.liq` (measurement and hand-back).

## Buffers and playback rate

Each input prebuffers 1 second. The input on air changes its playback rate by at most 500 ppm to bring its buffer back to 1 second. It never shifts for alignment.

The standby input follows the rate of the input on air, plus a learned correction for the clock difference between the two senders. It shifts its delay by up to 100 ms per second, with a buffer target between 0.5 and 2 seconds. When alignment is confirmed or a studio becomes standby, its target resets to its filtered buffer level, within those limits. Otherwise a skip or recovery could undo the alignment while the input on air returns to 1 second.

The standby input controls its own buffer again when its filtered level leaves the 0.5 to 2 second range, or 88 seconds after the last accepted match or gap, whichever was later.

Liquidsoap skips audio when a standby buffer is more than 0.25 seconds above its target. An input on air, or one without another studio on air, skips only above 2.25 seconds. These skips can be audible.

## Measurement

Liquidsoap measures stereo levels over each 20 ms frame and its last 10 ms. It reconstructs the first half and compares levels 10 ms apart in one query on an in-memory SQLite database, which is part of Liquidsoap. The script language is too slow for these sums.

- The first search compares at least 0.5 seconds of programme and can detect offsets up to about 460 ms either way. While B plays, Liquidsoap keeps its recent levels. It skips A's first frame, which can be incomplete. The first check then needs about 1 second of fresh audio from A, including the search margin.
- If the first search fails, the comparison grows to 3 seconds. After five seconds without progress, retries search almost 1 second either way.
- An offset above 3 ms needs three agreeing readings before the standby moves, or two during initial acquisition while A waits. A smaller correction can follow a single reading.
- Once a returning A is close, each check covers the last 0.4 to 0.8 seconds. A failed check is retried after 0.4 seconds, a wide search after 2 seconds.
- With A on air, it measures about every 2.5 seconds for 40 seconds after a gap or skip, then every 8 seconds. A failed check or a possible jump is checked again sooner, unless nothing has matched for 88 seconds.

A gap, skip or shift requires fresh audio from A, and an uncertain match never counts as aligned.

The clock correction learns from small offsets between accepted measurements. A jump never changes it, and it survives an outage.

## Return to studio A

In automatic mode, when A becomes ready again, B stays on air until four fresh checks within 4 seconds each show an offset below 1 ms. That usually takes 4 to 8 seconds. A takes over after it has been ready for 2 minutes without interruption, or at once when B drops.

## Reading the log

Each measurement writes one `[align:3]` line:

- `on_air` is the active source when the line is written.
- `measured_offset_s` is the estimated offset in seconds over the measurement window. Positive means B is late, negative means A is late, and `null` means no reliable match.

Some `null` lines are normal, for example around a song change or in audio with an even or repetitive level. A number can still be discarded when it is out of date.

## Limits

- The offset is an estimate. A switch above 2 ms remains possible.
- If the input on air drops before the standby is aligned, the switch can jump.
- A steady beat combined with an offset above 460 ms can produce a false match.
- Different programmes can prevent a match, so A returns after 2 minutes, or produce a false one.
