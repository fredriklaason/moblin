# Four SRT and SRTLA candidates

These short local trials follow the [17-round audit](AUDIT.md). The sender
includes the late-handshake guard. For the group, burst and RTT trials,
both arms use the research branch's retry routing and adaptive registration.
That combination shares ideas with #649 but has different registration
timers and extra setup logic. None of these comparisons measures the net
effect of installing the two PRs together. The research switches stay off
in the app.

## 1. Retry the current SRT handshake

**Advance independently.** Compare Classic with and without retries on
Moblin and BELABOX receivers, both using the patched SRT listener. Each
batch contains two seeds, four single-packet losses, ordinary startup
and high network RTT, at 1,000 ms SRT latency. For each of induction and
conclusion, lose either the request or the reply. Count the first delivered
frame of a verified second of picture and tone, including reconnect waits.

| Batch | First try after loss, control → retry | Median time, control → retry | Extra sends on four high-RTT starts |
|---|---:|---:|---:|
| Initial 250 ms timer | 0/16 → 16/16 | 11.58 → 1.57 s | 4 |
| RTT-based conclusion timer | 0/16 → 16/16 | 11.62 → 1.57 s | 2 |

Ordinary starts sent two handshake packets in both arms. A repeated
induction challenge no longer restarts the conclusion timer. A premature
conclusion cannot complete an opt-in retry session. Tests cover a lost
peer, late replies, stop, success, and a delayed transition that must
not extend the five-second timeout.

At 2,000 ms on a fresh seed, losing two conclusion replies or losing
one reply in each phase produced no verified media in the 14-second
window on either control receiver. Retries returned verified A/V
in 2.83–3.09 s in all four cases. Both fresh high-RTT starts still sent
one extra packet. This timer reduces some redundant traffic without
guaranteeing its elimination. The roughly ten seconds saved in the
single-loss tests includes the harness's five-second reconnect wait.

## 2. Pace large bursts

**Keep opt-in.** Fixed x264 encoding, two-second keyframes, 24 s per case,
4.5, 6, 8 and 10 Mbps at 1,000, 2,000 and 3,000 ms. Enable both keyframe
pacing and the 64 kB unsent-queue trigger. Count decoded picture
mismatches against that run's encode, separately from missing slots.

| Steady 80 kB queues | Control | Paced |
|---|---:|---:|
| 4.5 and 6 Mbps combined | 0 | 0 |
| 8 Mbps | 179 | 0 |
| 10 Mbps | 182 | 79 |
| Overflow drops, all rates | 2,614 | 275 |

With 512 kB queues both arms had zero mismatches. Paced packets reached
207 ms of age on steady links. Packet age includes time waiting on other
send limits. The fresh 2,000 ms comparison at 8 and 10 Mbps reduced
shallow-queue mismatches from 120 to zero. Neither fresh deep-queue arm
had any. Test VideoToolbox before attributing these bursts to iPhone
encoders.

On the varying two-phone walk, verified live share went from 40.87% to
42.23% across 12 pairs. The unpaced 10 Mbps, 3,000 ms run failed to
recover a verified second after the blackout. On the two fresh walks,
verified live share fell from 29.06% to 28.19% with pacing and damaged
live time rose from 23.63 to 25.03 s in 46 observed seconds per arm.
A fixed 8–10 Mbps source can greatly exceed available capacity here.

## 3. Recover after the receiver forgets the group

**Keep the all-path check.** At 3.5 s the relay routes traffic to another
BELABOX process with empty state. A separate control moves only Wi-Fi.
The probe supervisor lives in Python. A receiver response confirms
control connectivity, not capacity.

| Policy | Mean longest unverified interval after a full move |
|---|---:|
| Timeout plus five-second wait | 10.35 s |
| Detect rejected group only | 7.23 s |
| Probe after timeout only | 5.33 s |
| Detect and probe | 2.28 s |

Three trials per arm span 1,000–3,000 ms. All 12 partial moves and
12 healthy controls stayed in one session. A second batch on fresh
seeds used the tightened membership check. Rejections from a joining
path are ignored and paths absent at the next rejection lose their
evidence. The six partial moves stayed connected. Full-move gaps with
both changes were 1.27, 2.27 and 3.27 s versus 10.37, 10.30 and 10.37 s.
These are unverified source-time intervals, not a stopwatch reading
of player downtime. An app implementation still needs to integrate the
reconnect supervisor and preserve stop and retry behavior.

## 4. Calibrate Fight at startup

**Retain five updates for further testing.** The original controller,
one seeded sample and five calibrated samples each ran on five profiles
at the three SRT latencies. Healthy high-RTT links had 210–375 ms
nominal round trips. Across 37 observed seconds per arm, the requested
video rate averaged 313, 722 and 1,167 kbps respectively. Simulated clip
time was 31, 31 and 8 seconds. On the mixed handoff the five-update
arm spent 24 seconds on clips versus 23 for Fight.

A dropped induction inflated the original calibration. In one run
the controller replaced 27.7 ms with 186.5 ms. The first guard
ignored retransmitted handshakes. On two fresh delayed starts the
reported 38.0 and 22.6 ms passed through unchanged. On two fresh
healthy high-RTT paths at 2,000 ms, clip time fell from 20/24 s to
0/24 s. The two capacity-collapse trials went from 22/26 to 16/26 s.
More retransmissions were needed in both comparisons.

## Reproducing the tests

From tools/srtla, use the [field preparation instructions and source
credits](README.md#real-video-and-paired-field-measurements). To generate
references in a new directory, run the following and point the
[batch commands](README.md#matched-candidate-batches) to the resulting
files.

```sh
python3 - <<'PY'
from pathlib import Path
from harness import fixture
out = Path("report/references")
out.mkdir(parents=True)
for name, seconds in [("greenwich", 14), ("greenwich", 17), ("kabukicho", 24)]:
    fixture(out / f"{name}-{seconds}.mkv", seconds, True, 4500, Path(f".build/field/{name}.webm"))
PY
```

The CSVs are under report/round18 in handshake (first timer), backoff
(revised timer), pacing, group, rtt and validation/{handshake,group,pacing,rtt}.
The final code runs the revised versions. The initial timer and unguarded
calibration are historical comparisons. Verified live share divides the
sum of verified live frames by 30 times the observed complete seconds.
The simulated switcher cuts below 800 kbps for one second and returns
at 2,000 kbps for three. The media checks use a synthetic 997 Hz tone.
Physical carriers, speech, battery, hardware encoding and an actual clip
switcher remain untested. Seeds reproduce schedules, not host timing.

Run the RTT interaction test with the same 14 s reference and the
`--interaction` switch. Four arms cross the retry switch and calibration
on each of three seeds at 2,000 ms on high RTT and a capacity collapse.
The initial all-or-nothing guard is in interaction. The second version
is in phase. To combine completed batches from this round locally, run

```sh
python3 score_candidates.py report/round18/{handshake,backoff,group,pacing,rtt,validation/*,interaction,phase} --combined report/round18/results.csv
```

### Handshake and bitrate interaction

On high RTT with retries enabled, rejecting all calibration measurements
after any retry put the simulated switcher on clips for 10 of 36 seconds.
On seed 1941 the conclusion was retransmitted. The first update received
zero reported RTT and no estimate. The revised policy retained the
unretried 202 ms induction measurement, ignoring the 619 ms total. On
that seed the mean target went from 389 to 1,276 kbps and clip time
from 10/12 s to 0/12 s. Retransmitted inductions never supply an estimate.

On the final three high-RTT pairs with retries enabled, Fight spent
30/36 s on clips versus 0/36 s for calibrated Fight, at the cost of 77
media retransmissions versus 3. On the capacity collapse it was 33/39 s
versus 24/39 s and 60 versus 142 retransmissions. Without retries, the
high-RTT calibrated runs went from 0 to 10 seconds on clips between
batches despite the same policy. In the last collapse runs without
retries, calibrated Fight exposed 1.27 seconds of damaged live media
versus 0.07 for Fight. The small samples and scheduling variance limit
claims about the size of the gain.

### Coverage and caveats

All 345 outcomes across revisions remain in the local results. The
five failed recovery checks were the four repeated-loss handshake
controls and the unpaced 10 Mbps walk. A recovery pass can still have
damaged video. Some concurrent runs overlapped builds. Encoder lateness
exceeded 33 ms in 36 trials, including just one of 48 validation trials
(a partial-move control), and neither interaction batch had a late trial.
The 24-second maximum here cannot establish long-term reliability.
