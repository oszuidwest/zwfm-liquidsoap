# Studio alignment

The studios use separate connections and clocks. When they carry the same programme, Liquidsoap increases or decreases the delay of the standby studio to reduce jumps when switching. The code is in `conf/lib/41_source_studio.liq` (buffer and playback rate) and `conf/lib/42_studio_align.liq` (measurement and hand-back).

## Buffers and playback rate

Each input prebuffers 1 second. The input on air changes its playback rate by at most 500 ppm to bring its buffer back to 1 second. It never shifts for alignment.

The standby input follows the rate of the input on air, plus a learned correction for the clock difference between the two senders. It shifts its delay by up to 100 ms per second, with a buffer target between 0.5 and 2 seconds. When alignment is confirmed or a studio becomes standby, its target resets to its filtered buffer level, within those limits. Otherwise a skip or recovery could undo the alignment while the input on air returns to 1 second.

The standby input controls its own buffer again when its filtered level leaves the 0.5 to 2 second range, or 88 seconds after the last accepted match or gap, whichever was later.

Liquidsoap skips audio when a standby buffer is more than 0.25 seconds above its target. An input on air, or one without another studio on air, skips only above 2.25 seconds. These skips can be audible.

## Measurement

Liquidsoap compares 3 seconds of level measurements from both studios. The search covers ±1 second, narrowing to ±300 ms when a recent match puts the expected remaining offset below 20 ms. A gap, skip or shift requires fresh audio, and an uncertain match never counts as aligned.

- Liquidsoap polls every half second and normally measures every 25 seconds.
- While A waits to return, it measures as soon as enough fresh audio is available.
- During the 88-second window, it retries failed checks and measures more often until it has estimated the clock difference at least twice and the latest adjustment is below 40 ppm.
- For up to 25 seconds after a shift, it rechecks unconfirmed alignment when the narrow search applies.

The clock correction uses matches at least 30 seconds apart, without a gap or skip between them. It survives an outage.

## Return to studio A

In automatic mode, when A becomes ready again, B stays on air until a fresh narrow check confirms an offset below 1 ms. A takes over after it has been ready for 2 minutes without interruption, or at once when B drops.

## Reading the log

Each measurement writes one `[align:3]` line:

- `on_air` is the active source when the line is written.
- `measured_offset_s` is the estimated offset in seconds over the measurement window. Positive means B is late, negative means A is late, and `null` means no reliable match.

Some `null` lines are normal, for example around a song change or in audio with an even or repetitive level. A number can still be discarded when it is out of date.

## Limits

- The offset is an estimate. A switch above 2 ms remains possible.
- If the input on air drops before the standby is aligned, the switch can jump.
- Different programmes can prevent a match, so A returns after 2 minutes, or produce a false one.
