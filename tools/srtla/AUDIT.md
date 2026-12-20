# SRTLA evidence review, rounds 1–17

**Submit the late-handshake fix on its own.** Prepare bounded handshake retries as the next small change. The strongest candidates for phone testing are registration after silent address changes and routing around an unresponsive path. Keep the current app defaults for pacing, bitrate, recovery and latency.

Reviewed the experiments through `1a48ca88f` against upstream `a980b9e1c`. The [standalone fix](https://github.com/fredriklaason/moblin/commit/01bb4d448f41914a8995aa00381e6f292399c084) is independent of this branch. The numbered references below point to local captures under the ignored `report/` directory. The numbers and decisions here can be read without those files.

## Ranked changes

Priority combines likely impact on streamers, how well the tests isolate the change, regression risk and the amount of work required in Moblin. Each comparison uses its own control. The rankings are judgments about the next engineering step. The trials do not measure how often these failures happen in the field.

| Rank | Change | Benefit observed | Regression risk | Decision |
|---:|---|---|---|---|
| 1 | Ignore late Swift SRT handshake replies | Prevents repeated connection callbacks and extra setup packets | Low, state check only | Ready for review on the fork |
| 2 | Retry lost SRT setup packets within the original timeout | About 10 s faster startup in each of four injected loss cases | Low to medium, duplicate replies and timer cancellation | Isolate next, add sender tests |
| 3 | Refresh SRTLA registration and stop using rejected paths until confirmed | Kept four streams connected across eight simultaneous endpoint changes | Medium, stale mappings, receiver limits, control traffic | First device trial for handoffs |
| 4 | Prefer responsive paths for new traffic | Large gains during one-way uplink failures | Medium, delayed feedback can hide a usable path | First routing change to isolate |
| 5 | Send requested retransmissions on another responsive path | Recovered the remaining missing messages on two repeated failure routes | Medium, ordering, data cost and deadlines | Compare against rank 4 alone |
| 6 | Pace large bursts at a fixed rate | Eliminated picture mismatches on six steady tests at 8 and 10 Mbps | Medium, up to about 200 ms of holding and queue dependence | Test with hardware encoding |
| 7 | Detect a lost receiver group and probe before reconnecting | Shorter outage in one receiver restart comparison | Medium to high, false teardown of a healthy stream | Separate client and supervisor tests |
| 8 | Request a keyframe on recovery | More clean returns in fixed-rate tests | Medium to high, large bursts during congestion | Prototype with the phone encoder first |
| 9 | Limit bitrate during a collapse and restore after recovery | Improved partial returns, variable viewer benefit | High, reduced picture quality and longer clips | Require real switcher evidence |
| 10 | Give previously retried packets a second chance | Better initial walking results, weaker repeat | Medium to high, extra load when capacity is scarce | Hold |

### Handshake scope

The fork changes three production lines in the Swift SRT sender. A late induction used to cause another conclusion. A duplicate conclusion could replace the peer socket ID and notify the stream again. The callback schedules encoder and writer startup. Replaying both replies after connection and after stop produced four packets and three connection callbacks on the retained sender. With the guard the totals stayed at two packets and one callback. The regression test failed four assertions before the fix. Both sender tests passed ten repetitions on Mac Catalyst afterward.

The wrapper normally releases a sender when closing. The after-stop test exercises the sender directly. The guard does not identify a reply from an old session while another is connecting. It leaves liveness timestamps, reconnect timing and retransmission policy alone.

The proposed follow-up only concerns SRT induction and conclusion. In round 6, dropping each request or reply once gave first verified A/V at 11.67–12.06 s without retries and 1.63–1.87 s with retries. Each loss type ran once per arm. The improvement includes avoiding a full reconnect wait. Keep SRTLA group creation out of that comparison. Test timer cancellation on success, stop and timeout, delayed replies, the transition from induction to conclusion, and an unreachable peer. Preserve the existing five-second connection deadline.

### Rebinding and receiver recovery

- Round 5 changed every port twice and one local IPv4 address without informing the sender. Across four matched 30 s pairs the original sessions confirmed 0 of 20 new endpoints, while refresh confirmed all 20 within 609 ms. Verified A/V rose from 32.37 to 116.13 s out of 120. Staggered changes raised it from 19.17 to 43.27 s out of 60. These are forced endpoint changes on one Mac. iOS path notifications can change the outcome.
- In round 6, repeated changes pushed the pinned BELABOX receiver past its eight-connection group limit. Fixed refresh failed all six recovery checks. The adaptive arm passed six, including the revised seed 7 runs that exclude a rejected path. The comparison mixes revisions. Test that exclusion directly and keep the last usable path working. A registration reply alone does not establish video recovery.
- In round 7, rapid registration reduced mean unverified time from 3.17 to 1.59 s in five simultaneous changes at 4.5 Mbps. In five overlapping cases with retry routing, passes rose from 2 to 5. Both policies failed the first three overlapping cases with classic routing. A healthy high-RTT run saw 51 extra registrations versus 3. Measure radio traffic and power before shortening intervals.
- A lost group creation reply can leave an allocated group. One retry needed fresh sockets. Receiver group rejection plus probes shortened one unverified gap from 10.37 to 1.47 s. A single rejected path must not disconnect healthy peers. A fixed one-second reconnect wait consumed 21 attempts versus 17 across five outages and sometimes returned later. The probe supervisor runs in the harness.

### Separating failover from retransmission routing

The harness `retry` mode includes both responsive-link selection and alternate routing. In round 11 the six-scenario comparison separated them. Over 81 measured seconds, classic supplied 34.43 verified live seconds, failover alone 60.60 and retry 65.57. Failover passed 6/6 strict checks with 235 missing packets, retry 5/6 with 400. Each feature needs its own test.

Across 12 modeled failures at 1000 ms, 4.5 Mbps and the same Surge, rapid registration and recovery keyframes, retry reduced damaged live time from 43.83 to 28.37 s and clips from 57 to 21 s at the 800/2000 setting. It lost 0.97 s of verified live time on fault seed 311. The aggregate benefit survived all five switcher settings. Each row reuses the same 210 measured seconds per arm. Wins count pairs with more verified live frames, ties are omitted.

| Cut / return, kbps | Classic live | Retry live | Additional verified seconds | Wins / ties / losses |
|---|---:|---:|---:|---:|
| 800 / 800 | 59.13% | 79.83% | 43.47 | 12 / 0 / 0 |
| 800 / 2000 | 51.98% | 76.49% | 51.47 | 11 / 0 / 1 |
| 1200 / 1200 | 38.33% | 56.63% | 38.43 | 12 / 0 / 0 |
| 1500 / 1500 | 31.43% | 49.16% | 37.23 | 11 / 1 / 0 |
| 2000 / 2000 | 22.81% | 37.30% | 30.43 | 8 / 1 / 3 |

Round 1 saw 54 missing messages fall to zero with failover in three Moblin Wi-Fi and cellular replays. The BELABOX comparison still missed 12. Round 2 isolated alternate routing against failover, reducing missing messages from 17 to zero on the two-link uplink failure and 38 to zero on the three-link commute. Each arm repeated seed 7 three times.

Round 10 replayed two recorded throughput fades three times each. Retry had no missing messages versus 262 for classic and recovered all 210 measured live seconds. The loss, jitter and RTT did not come from synchronized radio captures. The recorded windows and round 11 modeled cases are separate sets of 210 seconds. No result here establishes the gain with stock app settings.

## What to keep in the lab

| Experiment | Evidence and decision |
|---|---|
| Earlier failover, confirmed-path preference and lower RTT | Round 11's early plus confirmed combination went from 6/6 versus 3/6 strict passes to 5/8 versus 8/8 on shifted handoffs. Adding low RTT to the combination passed 1/6 on the original schedule. Keep the simpler control. |
| Timed repairs and congestion guards | Round 2 repaired all 32 missing messages on a feedback fault at a cost of 907 to 1,250 retries. On a longer existing comparison the largest impairment rose from 4.00 to 5.87 s with different encodes. Round 3's guard saved 417 retries but lost seven messages. Avoid unconditional extra sends. |
| Burst, paced, capacity-gated and per-link replay | A useful low-rate result in rounds 7–8 reversed under higher load. Round 9's combined gate released zero packets in eight adaptive runs. Round 10 released 16 of 515 planned packets. Neither replay arm in round 11's six-case comparison sent any. Timing differences without action cannot establish a benefit. |
| Immediate, delayed and damage-triggered keyframes | Round 8's fixed-rate passes rose from 9/12 to 11/12 with recovery frames, but one mixed run lost 4.53 s versus 2.60 s. In round 9 immediate passed 9/9 versus 7/9 delayed. Round 12's damage trigger increased damage in 13/20 cases. A one-second GOP in round 14 recovered 7/15 versus 3/15 with two seconds. Test keyframe size, delivery and encoder support together. |
| Audio-first, Fight, Roam, Blend and hybrid bitrate control | Reconstructed round 3 sessions favored the earlier baseline for active A/V. Roam improved two-link handoffs while Fight led three-link walks. Round 4's Blend gained 26.33 live seconds on three links under one scene policy, then lost 11.83 s with the example configuration. Reconstructed timestamps and live arrival measurements are separate. |
| RTT calibration, Rebound and Surge | On two healthy high-RTT runs in round 9, Fight averaged 411 kbps and spent 20/24 s on clips. Calibration reached 1,456 kbps and zero clips but worsened some fault cases. Investigate the initial RTT sample separately. Round 10 Surge with immediate keyframes rose from Rebound's 55.10% to 72.57% verified live but exposed 1.5 s more damaged live video. Keep Surge as a comparison controller. |
| Adaptive health, accelerated ramp, catch-up and combined policies | In round 12 adaptive health improved verified live from 58.79% to 64.08% with the same 14/20 passes. The gated ramp acted five times. Catch-up gained 0.53 percentage points. The combined policy passed 20/20 but lost on held-out live share, 41.63% versus 47.88%. |
| Second chance, keyframe priority and gradual rejoin | In round 12 second chance raised total retries from 11,144 to 14,003. Round 13 showed 14/15 paired live gains, median 0.93 s. On three new seeds at 2000 ms it scored 39.61% versus 41.64%. Keyframe priority won only 6/15. Gradual rejoin exposed more damage and combined with second chance passed 0/15. |
| Live receiver monitoring | Round 14 detected 19,801 of 20,462 bad slots with 947 false alarms. Keep as diagnostic evidence. Consecutive slots are correlated. An external switcher must be tested for actual interruptions and false cuts. |
| Emergency cuts, delivery feedback and fixed pacing | Round 14's scripted 2 Mbps limit at 10.7 s yielded 12/15 partial returns versus 7/15 at 11.3 s. That trigger knew the schedule. Round 15's automatic emergency cut improved 4/15 to 13/15, but the end target fell from 5.10 to 2.85 Mbps and it lost 3.7 points at 2000/2000. Delivery feedback alone stayed at 4/15. Fixed 64 kB burst pacing reduced 329 picture mismatches to zero on steady controls, but repairs still covered 132 overflows at 10 Mbps. |
| Fast release, peak restoration and adaptive pacing | Round 16's combination improved final luma SSIM in 11/15 and verified live in 10/15 against original release without pacing. Its share was 47.9% versus 42.4%, with 0.14 s more damaged live per trial. Fast release alone led at 2000/2000. Adaptive pacing alone beat fixed on only 3/15. The combination scored 39.0% on fresh round 17 seeds. |
| Hybrid pacing, deadline smoothing and probing | Round 17 hybrid alone recovered 15/15 partial returns versus 13/15. Across all combinations its mean paired effect on verified live was −1.30 points. Smoothing cut hard releases from 319 to 3 but raised steady queue drops from 71 to 430. Drop this implementation. Probes acted in 1/72 enabled walks and 2/6 garage exits. Both active garage runs reached the 8 Mbps target earlier, with opposite viewer outcomes. Hold. |

## Latency and measurement limits

Keep the app's 3000 ms default for now. Round 12 tested 250, 500, 750, 1000, 1500, 2000, 2500, 3000 and 4000 ms on nine matched cases. At the extremes, intact A/V increased from 62.61% to 83.44% while mean p95 delivery time increased from 315 to 4065 ms. The expanded set adds five cases at each priority setting and overlaps the original sweep.

| SRT latency | Strict recovery | Intact A/V | Verified live at 800/2000 | Clips in 287 s |
|---|---:|---:|---:|---:|
| 1000 ms | 10/14 | 77.72% | 59.86% | 77 s |
| 1500 ms | 12/14 | 78.09% | 59.58% | 75 s |
| 2000 ms | 13/14 | 80.30% | 59.30% | 80 s |
| 2500 ms | 13/14 | 79.33% | 58.28% | 82 s |
| 3000 ms | 12/14 | 80.49% | 54.51% | 93 s |

- The Mac harness uses local UDP and actual transport code. Some trials replay measured throughput. Wi-Fi queues, cellular loss, IP changes and relay conditions are modeled. The main walking comparisons used live x264 encoding and a synthetic 997 Hz audio tone. They cannot establish VideoToolbox behavior, speech quality, radio power or physical switching reliability.
- The later verified-live metric divides matching pictures with audible tone shown live by all available viewer slots in complete seconds from first delivery. The example switcher cuts below 800 kbps for one second and returns at 2000 kbps for three. Early rounds used other definitions, including similarity thresholds. A clean second, packet integrity, source fidelity and time on air answer different questions.
- In round 13 all 87 strict failures missed the same partial return. In round 14 the 80 kB queues dropped packets during large keyframes even on steady 8 Mbps tests. Two controls lost 60 pictures each. A larger queue removed the loss. This is a useful stress test, with no evidence that one depth represents all carriers.
- Treat small differences as inconclusive. Some runs shared host resources, and late encodes were rerun in several rounds. Fixed seeds reproduce schedules but packet timing still varies. Rounds 15–17 all record `belabox-patched` as receiver. In round 17 nine preliminary runs exceeded the timing limit and were replaced. The other 21 preliminary controls stayed in the sample.
- The app constructs the sender and client with the experimental flags off. The harness selects them in [Stream.swift](Sources/Harness/Stream.swift). Several controllers and keyframe triggers exist solely in the harness. Each upstream change should start from clean upstream code, with only its direct tests. Preserve the full research branch locally.

## When to move to a PR

1. **Handshake guard** — ready for maintainer review. No transport tuning accompanies it.
2. **Handshake retry** — reproduce all four loss cases repeatedly on the fixed sender with normal and delayed replies. Verify no post-stop sends, duplicate callbacks, prolonged timeout or healthy-start regression. Compare with the same receiver and one other receiver implementation.
3. **Registration and routing** — isolate refresh, responsive selection and alternate routing. Run matched healthy, asymmetric feedback, repeated rebinding, one-path failure, all-path failure and group-expiry cases. Check path reuse, stale acknowledgments, sequence wrap, last-link fallback and control traffic.
4. **Phone validation** — use two actual carriers, cellular plus tethered Wi-Fi and then a third Moblink path. Compare at 1000 and 2000 ms with 3000 ms as control. Include 0–10 Mbps swings, independent and shared outages, 80 and 512 kB lab queues and the actual clip switcher. Capture switch decisions, decoded video, audio gaps, retry traffic and battery use. Compare against the stock controller and hardware encoder.
5. **Stop rule** — advance a policy when its benefit repeats on fresh schedules and hardware, with no new disconnects or visible loss on healthy controls and no material increase in damaged live time. If the ordering reverses with realistic switcher settings, keep the policy experimental. Further broad combinations can wait.

## Evidence index

The initial set is [research/paired.csv](report/research/paired.csv). Each subsequent local report links to its run data.

- Setup and adaptation — [2](report/round2/observations.md), [3](report/round3/observations.md), [4](report/round4/observations.md), [5](report/round5/observations.md), [6](report/round6/observations.md), [7](report/round7/observations.md).
- Recovery and routing — [8](report/round8/observations.md), [9](report/round9/observations.md), [10](report/round10/observations.md), [11](report/round11/observations.md), [12](report/round12/observations.md), [13](report/round13/observations.md).
- Receiver checks and pacing — [14](report/round14/observations.md), [15](report/round15/observations.md), [16](report/round16/observations.md), [17](report/round17/observations.md).

For the routing table use [round 11 per-run metrics](report/round11/metrics.csv). Match classic and retry at 4500 kbps and 1000 ms by group and seed. Include mixed 23/199, high 131/431/571, squeeze 89/347/863 and fuzz 311/587/683/947. For each cutoff, sum the difference in verified frames and divide by 30. Compare against [modeled totals](report/round11/modeled.csv). Check [the separate six cases](report/round11/rerouting.csv) before attributing the full gain to alternate routing.
