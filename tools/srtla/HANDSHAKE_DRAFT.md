# Retry unanswered SRT handshake packets

## Summary

Losing a single handshake packet can leave the viewer waiting through a five-second connection timeout and another five seconds before Moblin tries again. This change retries the unanswered phase within the original timeout. It applies to SRT and SRTLA streams using Moblin’s Swift sender.

The sender retries induction after 250 ms, then 500 ms, then once per second. For conclusion, the first wait is twice the measured induction round trip, bounded to 250–500 ms. A retried induction uses 250 ms because the reply could belong to either request.

Duplicate induction replies keep the first challenge. An early conclusion reply cannot establish a connection. Connecting, stopping or timing out cancels the retry timer.

## Evidence

In the first scene, the network drops three consecutive induction replies. At eight seconds the original sender is still waiting to retry. The new sender has been delivering verified picture and tone since 4.42 seconds. The second scene shows a single lost request on a long route. The first verified picture arrives at 4.14 seconds instead of 14.95.

The video reconstructs receiver playback from recorded packet arrivals. The left audio channel carries the original sender’s test tone and the right carries the retry sender’s tone. The footage is a re-encoded excerpt of [Neo Tokyo — Kabukicho](https://commons.wikimedia.org/wiki/File:Neo_Tokyo_-_Kabukicho_-TOKYO_-_JAPAN_tour.webm) by Geisha Tv, [CC BY 3.0](https://creativecommons.org/licenses/by/3.0/).

The harness compiled the unchanged sender file from each revision. All 36 runs used Classic SRTLA with three simulated links on one Mac, 4.5 Mbps x264 and 2,000 ms latency. The two receiver configurations used Moblin’s patched SRT library with and without BELABOX. Each time below is the mean arrival time of the first frame in a continuous second of matching picture and 997 Hz tone.

| Scenario | Before | With retries |
|---|---:|---:|
| Connected on the first attempt after handshake loss | 0/12 | 12/12 |
| Three replies lost in succession | No verified media in 4/4 over 24 s | 4.42 s in 4/4 |
| One packet lost on a long route | 15.02 s in 4/4 | 4.07 s in 4/4 |
| No loss on a short route | 1.28 s in 4/4 | 1.28 s in 4/4 |
| No loss on a long route | 3.43 s in 2/2 | 3.44 s in 2/2 |

Five runs had encoder lateness over 33 ms. The healthy results show no meaningful timing difference in this sample. All 14 targeted Mac Catalyst tests passed, including timer cancellation, duplicate replies and both handshake phases.

## Merge Danger

An unreachable receiver can get up to seven induction requests during the same five-second timeout. A slow but healthy receiver can also get an extra request. The change touches connection setup for all Swift SRT senders. A revert requires no settings migration. Physical carrier handoffs and plain SRT on a real network remain untested.

---

## Local preparation

The candidate is `fix/srt-handshake-retries` at `26d541373`, stacked on `fix/srt-ignore-late-handshakes` at `01bb4d448`. The trials and Catalyst results above come from [round 19](ROUND19.md). The video uses the BELABOX trials. Rebuild from the saved runs with `python3 tools/srtla/evidence_handshake.py` from the repository root. The upload copy and chart are `handshake-retries-720p.mp4` and `handshake-summary.png` under `tools/srtla/report/round20/evidence`. Attach them under Evidence when publishing.
