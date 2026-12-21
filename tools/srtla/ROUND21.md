# Round 21 — Evaluating `irlserver/srtla_send` against Moblin

Four parallel Opus 5.5 experiments tested the highest-leverage mechanisms from `irlserver/srtla_send` against Moblin's SRTLA client, PR `#649` (`experiment/srtla-failover`), and Round 20's `FightGuard` across **774 scored VideoToolbox trials** plus unit, loopback, and Mac Catalyst suites.

**Takeaway:** Blindly porting `srtla_send`'s scheduler, stall gate, pending-NAK filter, or RTT-gradient guard would regress Moblin. The clear wins are three surgical correctness fixes: stale `NWConnection` callback filtering, one-shot REG3 grants, and 31-bit wrapping NAK range parsing. The 15 ms tail-flush timer and arrival-link SRTLA ACK attribution are small wins with Fight that merit a clean fixed-rate check before promotion.

## Track 1 — Surgical transport fixes (`t3/srtla-transport-experiments`, `d08ae13ea`)

312 VideoToolbox trials at 1,000, 2,000 and 3,000 ms (BELABOX and Moblin's patched SRTLA receiver), 332 Swift tests, 165 Python tests, 22 Mac Catalyst tests.

Fight (10 Mbps ceiling, 24 trials per arm across `steady`, `asymmetric`, `handoff`, `walk-carriers`):

| Arm | Mean verified source | Verified live | Damaged live | Clips | Retransmissions | Missing | NAKs |
|---|---:|---:|---:|---:|---:|---:|---:|
| control (`retry`) | 14.29 s | 189.93 s | 22.07 s | 156 s | 3,679 | 1,199 | 1,795 |
| ordered flush + 15 ms tail timer | 14.44 s | 198.40 s | 19.60 s | 150 s | 3,969 | 1,227 | 1,884 |
| arrival-link SRTLA ACKs + RTT | 14.41 s | 192.20 s | 18.80 s | 157 s | 3,425 | 1,257 | 1,575 |
| pending-NAK reorder filter | 13.71 s | 171.87 s | 26.13 s | 170 s | 4,205 | 1,375 | 1,936 |
| ACK + 50 ms NAK dedup | 14.39 s | 182.77 s | 17.23 s | 168 s | 3,695 | 1,290 | 1,554 |
| all four combined | 13.76 s | 169.03 s | 19.97 s | 179 s | 4,329 | 1,319 | 1,931 |

- **Pending-NAK deferral — reject.** Even with a shortened `2×RTT + 50 ms` timeout, handoff unverified gaps grew from 1.0–1.2 s to 2.8–3.1 s. Moblin depends on immediate per-NAK window cuts and `SrtlaLinkHealth` loss counts to abandon a dying link.
- **Ordered flush + 15 ms tail timer — promising with Fight (8-0-16 wins, +8.47 live s), slightly negative at fixed 6 Mbps (1-5-6).** Driven almost entirely by the tail timer (24,605 tail flushes vs. 96 ordering flushes).
- **Arrival-link SRTLA ACK attribution — fixes a real misattribution bug** (237–2,575 ACKs for packets sent on another link credited to the wrong window) and cuts Fight damaged time by 3.27 s and NAKs by 12%; slightly negative in the 1-seed fixed 6 Mbps batch.
- **Feedback deduplication — mixed.** BELABOX does not broadcast NAKs across links (25,615 ACK copies dropped, 0 NAK copies). Moblin's receiver repeats NAKs every 100 ms across links (798 NAK copies dropped, 3,288 resend exemptions), where dedup halved read NAKs but reduced live time (100.13 vs. 107.80 s).
- **31-bit wrap bug in `processSrtNak` — confirmed and fixed** in `Moblin/Media/Srtla/Common/Srt.swift`.

## Track 2 — `FightGuard` dual-window RTT gradient + MASD (`t3/srtla-gradient-masd-guard`, `aebd34ab9`)

270 VideoToolbox trials (180 scored across seeds 2101–2103, shared 2201, unseen 2301, plus combined restart runs), 316 Swift tests, 165 Python tests.

Pooled across 9 single-session trials per row (117 s observed):

| Route | Policy | Verified live | Damaged live | Clips |
|---|---|---:|---:|---:|
| distant | calibrated / guarded | 117.00 s | 0 s | 0 s |
| distant | gradient | 114.97 s (115 s obs.) | 0.03 s | 0 s |
| collapse | calibrated | 36.83 s | 5.17 s | 75 s |
| collapse | guarded (Round 20) | 31.43 s | 4.57 s | 81 s |
| collapse | gradient | 31.13 s | 4.87 s | 81 s |
| handoff | calibrated | 36.57 s | 8.43 s | 72 s |
| handoff | guarded (Round 20) | 35.23 s | 0.77 s | 81 s |
| handoff | gradient | 35.23 s | 0.77 s | 81 s |

- **Verdict — reject.** Per-tick `guard.csv` traces proved Round 20's `FightGuard` already revokes at the earliest possible tick (0.44–0.52 s after collapse onset), while SRT's smoothed `msRtt` stays flat for ~1.3 s. All collapse damage occurs at 1,000 ms latency (0 s at 2,000 and 3,000 ms) from media already queued on Wi-Fi *before* collapse onset—even plain Fight at 50 kbps loses the same span.
- **Bonus bug found:** startup calibration runs for a fixed 5 ticks even when SRT's 100 ms placeholder RTT persists past tick 5 after a restart, causing a false spike (`100 → 204 ms`) and an immediate `1400 → 400 kbps` cut. Calibrating until SRT's first real RTT sample is a cleaner follow-up.

## Track 3 — Stall gate, 1-in-100 duplicate probes, rejoin ramp, and sole-carrier (`t3/srtla-stall-gate-probes`, `7ad491ab0`)

192 VideoToolbox trials at 1,000, 2,000 and 3,000 ms across 6 fault routes (`walk` fixed & Fight, `handoff`, `asymmetric`, `dead-zone`, `blackhole`) and 2 healthy controls (`steady`, `distant`), 349 Swift tests, 167 Python tests.

| Group (trials/arm) | Arm | Verified live | Damaged live | Clips | Strict recovery | Retransmissions |
|---|---|---:|---:|---:|---:|---:|
| Faults (36) | retry (`#649`) | 400.37 s | 135.63 s | 172 s | 36/36 | 70,168 |
| Faults (36) | stall gate | 369.73 s | 160.27 s | 178 s | 36/36 | 92,747 |
| Faults (36) | stall + sole-carrier | 346.70 s | 165.30 s | 196 s | 36/36 | 92,440 |
| Faults (36) | layered (`#649` + stall) | 371.27 s | 150.73 s | 186 s | 34/36 | 87,243 |
| Healthy (12) | retry (`#649`) | 273.97 s | 2.03 s | 0 s | 12/12 | 18,489 |
| Healthy (12) | stall gate | 273.97 s | 2.03 s | 0 s | 12/12 | 18,249 |

- **Verdict — reject; validates `#649`.** BELABOX's `srtla_rec` sends every SRT ACK down every connection, so an uplink-only failure still receives inbound bytes and `srtla_send`'s silence pull never fires. Waiting 1–1.5 s for stale proof loses to `#649`'s NAK-driven failover, and on `asymmetric` the gate falsely excludes a healthy uplink with a slow downlink (+62% retransmissions).
- **Sole-carrier election hurt** (23 losses in 36 pairs, −53.67 s live): the 2× RTT handover margin never triggered once, and pinning all traffic to one degraded link performed worse than alternating.
- Redundant 1-in-100 duplicate probes, `probeLog` isolation, timeliness checks, and the rejoin ramp worked mechanically (55% probes acked, max 3× backoff, zero healthy regressions once unmeasured-RTT links were excluded from silence pulls), but could not recover the detection delay.

## Track 4 — Recovery hardening and physical device readiness (`t3/srtla-reconnect-hardening`, `23cee7daf` → cherry-picked onto `srtla-harness`)

306 Swift harness tests (3 consecutive runs), 10/10 loopback UDP reconnect cycles, 152 Python tests, 38 Mac Catalyst tests across 7 SRT/SRTLA suites.

- **Stale `NWConnection` callbacks — real bug, reproduced 3/3 times on loopback and fixed.** `RemoteConnection` receive and state callbacks captured `self` without socket identity, allowing queued packets or state transitions from a replaced socket to run on the new socket and stack duplicate receive loops. Tagged each socket with `SrtlaSocketGeneration`. Also present in `experiment/srtla-failover-recovery` (`73b6b7431`).
- **Duplicate/unsolicited REG3s — fixed.** `SrtlaRegistrationGrant` enforces a one-shot grant per REG2 sent (revoked on stop, `REG_NGP`, `REG_ERR`), preventing duplicate REG3s from repeating refreshes or clearing `groupExpiry`.
- **Per-link reconnect pacing & DNS re-home policy — added and unit-tested** (`SrtlaLinkReconnectPolicy`, opt-in under `recoverGroup`; `SrtlaDnsRehomePolicy`, pure helper not yet wired into `SrtlaClient`). Also identified a real DNS split-brain risk: default `.system` lookup resolves per `NWConnection`, so cellular and Wi-Fi can resolve to different receiver IPs.
- **Physical iPhone runbook — ready in [DEVICE_RECOVERY_TEST.md](DEVICE_RECOVERY_TEST.md).** Paired `Fredrik's iPhone (2)` (`00008160-00196C3014E00036`, iOS 27.3, Developer Mode on) is blocked only on generating a signing certificate for `Fredrik Laason (Personal Team)` (`D68UW7JV3P`) and updating `Config/User.xcconfig` (`Challengermode AB` `7H4787VJ8B` left untouched).
