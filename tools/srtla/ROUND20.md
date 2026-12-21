# Round 20 — When should a stream back off?

Keep bounded handshake retries separate. The receiver recovery branch is ready for signed device testing. Conditional pacing and startup RTT calibration remain research options. Neither has a consistent advantage when capacity collapses.

## Scope

All new media trials used the Swift research sender on one Mac, BELABOX with the patched SRT library, verified VideoToolbox hardware H.264, two-second keyframes and SRT latencies of 1,000, 2,000 and 3,000 ms. The video setting was 10 Mbps, a fixed request in pacing controls and a ceiling with Fight. The [field footage](README.md#footage-and-attribution) was real. The paths, failures and scene switcher were simulated.

The switcher goes to clips after one second below 800 kbps and requires three seconds at 2,000 kbps to return. These are comparison settings. Each verified live frame matches the sender’s encoded picture and has detectable 997 Hz tone. Damaged live time counts frames that fail either check while the switcher stays live. Clip time counts separately. This does not measure camera quality or speech intelligibility. The switcher scores complete seconds of delivery. A session can deliver good media while the viewer sees clips.

## Handshake

The [local draft](HANDSHAKE_DRAFT.md) and receiver replay use all 36 stored comparisons of the isolated sender from [round 19](ROUND19.md#checking-the-isolated-sender). Those runs are separate from this round’s counts. The retry branch remains at `26d541373`, based on the late-reply fix at `01bb4d448`.

## Receiver recovery

The local branch `experiment/srtla-failover-recovery` at `73b6b7431` adds one commit to `experiment/srtla-failover` at `da3c6e3d6`. Enable **SRTLA reconnect supervisor** in Debug and choose **Experimental failover** on the SRTLA stream. The setting defaults off. Stale-client filtering also affects plain SRT and other SRTLA modes. Expiry requires rejection across registered paths. With no registered paths, the existing timeout can still be needed. A probe answer establishes reachability, not usable upload capacity.

The isolated app passed 63 targeted Mac Catalyst tests. The unsigned iPhone app built with the same production sources. The paired device lacked a suitable Moblin signing profile, so foregrounding, locking, stopping from the UI, battery use and physical Wi-Fi/cellular handoffs remain unverified. The research supervisor passed ten stop/restart cycles using real loopback UDP. The first cycle waited beyond the five-second timeout. A late reply after stop produced no restart, an unrelated reply did nothing, and duplicate valid replies produced one reconnect.

All 36 combined replays dropped one conclusion reply and replaced the receiver at 11 seconds. They exercised the research implementation with Swift reconnect enabled in every arm. All 36 verified returns began in a fresh second session. A return starts at the first of 30 consecutive source frames with verified picture and tone and no delivery gap above 200 ms. Mean delay after replacement was 3.82, 4.68 and 5.76 seconds at 1,000, 2,000 and 3,000 ms respectively. The longest was 6.53 seconds. This comparison checks interaction with other policies. It cannot isolate how much time the supervisor saves.

The three routes were distant, collapse and handoff. The four policies were Fight, calibrated Fight with continuous pacing, guarded Fight, and guarded Fight with conditional pacing. They averaged 18.30, 18.15, 18.47 and 18.74 verified source seconds out of 24. A disconnected process does not flush its final switcher or pacing counters. Whole-session comparisons here use the arrival logs across attempts. Guard transitions are also logged before disconnect.

## Startup RTT

The guarded controller runs two copies of Fight on the same transport samples every 200 ms. One uses the ordinary RTT. The other floors the first five samples at the estimated startup RTT when it is at least 150 ms, capped at 250 ms. After a handshake retry it uses the measured induction time when available. It switches permanently to the ordinary controller for that connection on a new sender drop, oldest pending age over the larger of 400 ms and twice the startup estimate, or age over the estimate plus 120 ms with at least 75 packets in flight and new retransmissions. The ordinary copy has seen the traffic sent by the active controller, so it cannot reproduce an independent Fight run.

The table combines two passes of the three high-RTT routes. Each cell covers six 14-second trials with 78 switcher seconds. Times are totals across those six trials.

| Route and policy | Verified live | Damaged live | Clips |
|---|---:|---:|---:|
| Distant, Fight | 12.00 s | 0 s | 66 s |
| Distant, calibrated | 78.00 s | 0 s | 0 s |
| Distant, guarded | 78.00 s | 0 s | 0 s |
| Collapse, Fight | 12.00 s | 0 s | 66 s |
| Collapse, calibrated | 24.53 s | 3.47 s | 50 s |
| Collapse, guarded | 20.57 s | 3.43 s | 54 s |
| Handoff, Fight | 12.00 s | 0 s | 66 s |
| Handoff, calibrated | 24.13 s | 4.87 s | 49 s |
| Handoff, guarded | 23.40 s | 0.60 s | 54 s |

The guard stayed active on all six distant trials. It revoked on all 12 collapse and handoff trials. On the distant route all three policies delivered the same mean 13.02 verified source seconds. The difference in what viewers see comes from keeping the bitrate above the switcher cutoff. The guard preserved nearly all the verified live time during handoff but gave away four seconds during collapse with almost unchanged damage. The first pass also covered steady, asymmetric and queue routes. Calibration never activated in their nine guarded runs.

## Conditional burst pacing

The gate starts closed. It opens after four healthy 250 ms windows with smoothed acknowledgements at least 90% of offered bytes and retries at most 10%. Two short windows close it, as do an acknowledgement stall or a packet older than half the latency budget. A quick reversal lengthens the next opening delay. Held packets have less time available as in-flight age grows. The policy cannot protect the initial burst and may react late when capacity suddenly drops.

On the steady hotspot with an 80 kB queue, six 24-second runs per policy gave these totals. Both pacing variants largely eliminated overflow. There was no visible advantage to the extra gate here. Deep queues had no overflow with any policy in the first pass.

| Policy | Overflow drops | Retransmissions | Damaged live |
|---|---:|---:|---:|
| Unpaced | 1,783 | 7,149 | 5.40 s |
| Continuous | 5 | 2,249 | 0.03 s |
| Conditional | 10 | 2,213 | 0.03 s |

The moving route is the harder decision. The table uses only the two matched walking batches with seed 2201. Each row has six runs and 138 switcher seconds. The source column measures verified picture and tone on the original timeline, even when the switcher chose clips.

| Video policy | Mean verified source out of 24 s | Verified live | Damaged live | Clips |
|---|---:|---:|---:|---:|
| Fixed, unpaced | 9.47 s | 52.83 s | 60.17 s | 25 s |
| Fixed, continuous | 8.55 s | 48.03 s | 61.97 s | 28 s |
| Fixed, conditional | 9.51 s | 53.03 s | 59.97 s | 25 s |
| Fight, unpaced | 17.95 s | 55.97 s | 18.03 s | 64 s |
| Fight, continuous | 17.21 s | 54.13 s | 22.87 s | 61 s |
| Fight, conditional | 17.49 s | 55.17 s | 24.83 s | 58 s |

With Fight the gate saved six seconds of clips compared with unpaced delivery, but exposed 6.80 more seconds of damaged video. That is a poor trade for a streamer who wants the switcher to hide bad output.

## Counts and reproduction

The nine batches total 189 new trials. The recovery check passed in 187. Two fixed 10 Mbps walks at 3,000 ms drained but failed the recovery check, one unpaced in the first pass and one continuously paced in the second matched walk. Verified media returned at 23.62 and 23.65 seconds, too late to verify a full second inside the last two seconds of the 24-second route. Both remain in the results. Forty runs had encoder lateness above 33 ms, with a maximum of 107 ms. Several runs overlapped builds or other trials. Repeating the walks without an app build still gave four timing warnings out of 18. The sample is small and the repeats share a radio seed. Differences of a few frames are inconclusive.

The initial pass used seeds 2101, 2102 and 2103 in latency order. The repeats held seed 2201 constant. The RTT batch used 14 seconds of Greenwich. All other runs used 24 seconds of Kabukicho. The harness binaries were rebuilt as pacing and disconnect logging were added. Each batch stores binary hashes in its plan. The commands below use the completed harness and a fresh output directory. Set the two reference paths to the saved fixtures. Run from `tools/srtla` in Bash or Zsh.

```sh
./build.sh live
python3 check_reconnect.py --rounds 10
swift test -j 3
python3 -m unittest discover
short=report/round6/greenwich-14.mkv
long=report/round10/kabukicho-24.mkv
out=report/round20-replay
run_safeguards() {
    python3 candidates.py "$1" --reference "$2" --out "$out/$3" --jobs "$4" \
        --safeguards --video-encoder videotoolbox "${@:5}"
}
run_safeguards rtt "$short" rtt-vt 5
run_safeguards pacing "$long" pace-vt 5
run_safeguards rtt "$long" combined 5 --combined
for event in distant collapse handoff; do
    run_safeguards rtt "$short" "repeat-$event" 3 --shared-seed 2201 --event "$event"
done
run_safeguards pacing "$long" repeat-shallow 4 --shared-seed 2201 --event shallow
for label in adaptive-walk walk-check; do
    run_safeguards pacing "$long" "$label" 4 --shared-seed 2201 --adaptive-walk
done
python3 score_candidates.py "$out"/*/ --combined "$out/results.csv"
```

The harness passed 300 Swift tests and 164 Python tests. The research app passed 28 selected Mac Catalyst tests separately from the isolated recovery branch. App checks used local deployment targets of 27.2, the C++ runtime linker flag and ad-hoc signing for Catalyst. The iPhone build disabled code signing.
