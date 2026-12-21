# Round 19 — SRTLA recovery and 10 Mbps video

## What the viewer received

The strongest result is bounded SRT setup retries. They restored the stream on the first attempt in every challenged run. Receiver recovery also held up through repeated restarts. Keep pacing and startup RTT calibration experimental. Both helped on steady links and could expose more broken pictures during a handoff.

These are short local replays on a single Mac. The receiver combines BELABOX with Moblin's patched SRT library. The setup tests also use the patched library directly. We used Greenwich and Kabukicho footage from the [field fixtures](README.md#real-video-and-paired-field-measurements). Wi-Fi and cellular links are simulated. No physical carrier handoff, iPhone encoder, battery measurement or external clip switcher was involved.

Each verified frame matches the decoded sender picture at the same timestamp and has a detectable 997 Hz tone at the receiver. This measures transport damage against the encoded stream. It cannot judge how closely the encoder preserved the camera original or how intelligible speech would sound. A verified return needs 30 consecutive source frames in one session with at most 200 ms between deliveries. A recovery pass also needs a verified second at the end and successful drain. Missing time includes startup unless marked otherwise.

There are 280 scored trials in two files. The main results file contains 244 trials, including 144 with confirmed hardware encoding. Of the 244, 232 passed the recovery check. The 12 failures comprise four triple-loss setup controls, six repeated restart controls and two paced walks. All are in the results. In 27 runs the encoder missed a scheduling deadline by over 33 ms. The longest lateness was 95 ms. Do not interpret small differences as reliable wins. The initial incomplete setup pilot, encoder smoke checks, short pacing diagnostics and 18 Python-only reconnect comparisons are separate from these totals.

## Handshake retries

We dropped three consecutive replies from the same phase, or one packet on a long route. Each case ran with both receivers, Classic SRTLA, a 4.5 Mbps source and 2,000 ms SRT latency. The table gives mean arrival time of the first frame in a verified second, measured from the start of the 24-second trace.

| Loss | Usual timeout | Retry within the same connection |
|---|---:|---:|
| Three induction replies or three conclusion replies | No media in 4/4 | 4.38 s in 4/4 |
| First induction request or first conclusion reply on the long route | 15.09 s in 4/4 | 4.09 s in 4/4 |

The sender retried the active handshake phase. All eight retry runs used one connection attempt. The controls made three attempts under triple loss and two under single loss. The first 14-second pilot ran out of time before some controls saw all three losses. We excluded that incomplete batch and repeated the whole design at 24 seconds. The scorer checks the injected messages and their counts against the plan. These timings are from the research sender.

## Recovering a receiver group

The Swift supervisor uses a separate UDP probe to check that a receiver responds. A positive response can shorten the normal five-second wait. Consecutive short sessions impose minimum waits of 0, 0.5, 1, 2, 4 and finally 5 seconds. Ten connected seconds reset that backoff. Explicit stop cancels pending work. Both the timer and the probe callback carry an attempt number. The app checks the originating SRTLA client again when delivering a connection change on the main queue.

In the app the debug setting is off by default. It enables group detection and adaptive registration on SRTLA streams. Probes skip disabled direct paths. A disabled named Ethernet interface suppresses Ethernet probes because the probe selects an interface type. Moblink relays are outside this check. An answer only establishes reachability, and cannot predict uplink capacity.

The harness starts a persistent Swift process per candidate run. It uses the same supervisor, timer and Network framework prober. The Python relay fans out its loopback probe through the modeled uplink and return queues to BELABOX. Python launches each new media process on the Swift decision. This exercises the reconnect policy and receiver replies. It does not exercise the whole app UI or physical interface selection. The older Python probe remains available as a comparison.

| Fault at 4.5 Mbps and 1,000 / 2,000 / 3,000 ms | Usual reconnect, x264 | Detect and probe, x264 |
|---|---:|---:|
| Fresh receiver at 3.5 and 15.5 s, verified after both | 0/3 | 3/3 |
| Same runs, mean unverified source time after encoding began | 20.08 s | 5.47 s |
| Receiver change during loss of all three uplinks, mean longest unverified interval | 10.58 s | 3.93 s |
| Only Wi-Fi moves and one cellular uplink drops, stayed in the original session | 3/3 | 3/3 |

A change counts only after registration. For repeated changes the scorer requires fresh source frames between changes and again after the last one. Buffered packets from before the change cannot satisfy the check. The first valid frame may reach the viewer later than the corresponding source timestamp. The six measured delays from a full restart to verified arrival in the repeated x264 trials ranged from 2.54 to 5.27 seconds.

A repeat with hardware encoding passed all nine Swift recovery checks. None of the 18 hardware runs exceeded 33 ms of encoder lateness. Across both encoders the candidate recovered after both restarts in 6/6 runs versus 0/6 controls. Mean unverified source time after the first encode fell from 20.13 to 5.46 seconds per repeated restart run. For the overlapping outage the mean longest gap fell from 10.62 to 3.94 seconds. All 12 split-receiver trials kept the original connection.

The app integration remains on the research branch. The client identity guard applies to both SRT sender implementations, including plain SRT. The end-to-end trials used the Swift sender and the harness delegate. The app builds and unit tests cover the preference and lifecycle checks separately. A device run still needs to exercise the media pipeline, stream stop during reconnect and actual interface changes before isolating this for upstream.

## Burst pacing at a 10 Mbps target

We required hardware H.264 from VideoToolbox and checked the reported hardware property. The Mac used its AVE encoder at 1280 × 720, 30 fps. The 10 Mbps setting produced about 8.77 Mbps of multiplexed transport stream with VideoToolbox and 10.18 Mbps with x264. Compare policies within each encoder. A target is not a measurement of output bitrate.

On the steady route with an 80 kB queue the three latencies used one matched seed each. Counts are sums across three trials per arm. The deadline drain releases extra packets at the pacing rate after 100 ms, up to twice that budget. Other pacing arms use the normal 1.5× rate with the indicated hold budget.

| Policy | Hardware overflow / picture mismatches | x264 overflow / picture mismatches |
|---|---:|---:|
| No pacing | 1,011 / 118 | 1,684 / 177 |
| 100 ms with deadline drain | 139 / 53 | 659 / 58 |
| 200 ms | 6 / 0 | 223 / 0 |
| 300 ms | 7 / 0 | 152 / 0 |

All 12 hardware runs with 512 kB queues had zero picture mismatches. Under fixed 10 Mbps on the walking trace, verified live share fell from 35.8% without pacing to 30.6% with 200 ms. The 300 ms arm missed one recovery at 2,000 ms. The preliminary 8 and 10 Mbps hardware comparison at 2,000 ms also favored pacing on the shallow queue and lost verified live time on the walk.

A separate rate sweep compared the 1.5× pacing multiplier with 1.2× at 200 and 500 ms. At 1.2× with 500 ms, all six shallow-queue trials had zero overflow. The three x264 trials needed 949 retransmissions versus 3,437 at 1.5× with 200 ms. With only 200 ms at 1.2× the x264 runs had 58 mismatched frames. On the walk the 500 ms budget allowed packet ages up to 513 ms and increased the mean longest x264 gap from 13.57 to 16.63 seconds. One 1.5× hardware walk at 2,000 ms missed recovery. Keep the extra hold out of app defaults.

## Fight on long links

The six profiles cover a healthy local route, high propagation delay, dissimilar RTTs with a lossy slow return, a sudden collapse, a local queue under load, and a complete outage with a 0–10 Mbps per-link transition. Each profile crossed two encoders with three matched settings of 6 Mbps at 1,000 ms, 8 Mbps at 2,000 ms and 10 Mbps at 3,000 ms. Rates and latency therefore vary together. Both arms use setup retries and the harness's responsive path selection, alternate retransmissions and adaptive registration.

For the first five controller updates, calibration can supply a floor from the setup RTT. It needs an estimate of at least 150 ms, caps it at 250 ms and discards a retried induction. The simulated switcher cuts below 800 kbps for one second and returns at 2,000 kbps for three. Use verified live time alongside clip time. A lower clip count can expose damaged frames.

| Profile and measurement | Fight | Calibrated Fight |
|---|---:|---:|
| Stable high RTT, x264 clip seconds / observed | 31/37 | 0/37 |
| Stable high RTT, hardware clip seconds / observed | 31/37 | 0/36 |
| Sudden collapse, damaged live seconds across both encoders | 0.00 | 3.40 |
| Handoff, damaged live seconds across both encoders | 0.13 | 4.00 |
| Handoff, overflow drops across both encoders | 34 | 566 |

All 72 runs recovered by the end. On the asymmetric route, the fast initial link could leave the calibration inactive. Differences on inactive controls illustrate the amount of timing noise. A single handshake cannot characterize every path used later.

## Interaction

The 24 hardware runs used a 10 Mbps ceiling and 2,000 ms SRT latency. Each run dropped one conclusion reply and switched the receiver at 11 seconds. The three profiles were distant, collapse and handoff, each with two seeds. Every arm enabled handshake retries, receiver detection, Swift probing and the research implementation of responsive path selection, alternate retries and registration refresh. These options parallel the failover proposal. This was not a build of the published branch.

| Additional features | Recovered | Mean verified seconds out of 24 | Handoff picture mismatches |
|---|---:|---:|---:|
| Neither | 6/6 | 18.83 | 73 |
| Pacing | 6/6 | 19.04 | 40 |
| Calibration | 6/6 | 18.60 | 93 |
| Both | 6/6 | 18.66 | 87 |

The full combination recovered every time. Its handoff runs still averaged 4.55 seconds of missing or damaged media after encoding began versus 3.97 seconds with neither addition. The sample is too small to rank small differences. The switcher resets at reconnect, so the comparison uses the whole verified source timeline instead of extrapolating complete switcher bins across sessions.

## Local checks and scope

The local device-testing branch `experiment/srtla-receiver-recovery` starts from the round 18 research tree. It adds just the app integration, session checks and corresponding tests and delegate updates. Its isolated Swift build passed 54 targeted tests. It depends on experimental transport code already in that tree, so it is unsuitable as a direct upstream diff.

The integrated research tree passed 289 Swift harness tests, 160 Python tests, 12 additional hardware encoder checks and 28 targeted Mac Catalyst tests. The hardware checks included keyframe timing, continuity, resume, decoding and comparison to generated source frames. The harness linked the installed Homebrew SRT library with a deployment-target warning on this Mac. The receiver tests themselves used the patched library.

## Reproduction

Prepare the [reference excerpts](ROUND18.md#reproducing-the-tests) and use a fresh output directory. Commands below run serially by default. The recorded batches used concurrent jobs and some overlapped builds. Each plan records binary digests, the matched conditions and execution order. Use the same binary for every arm within a comparison.

```sh
cd tools/srtla
./build.sh live
./peers.sh belabox-patched
out=report/rerun19
short=report/references/greenwich-14.mkv
long=report/references/kabukicho-24.mkv
python3 candidates.py handshake --field --reference "$long" --out "$out/setup"
python3 candidates.py group --field --swift-reconnect --reference "$long" --out "$out/swift"
python3 candidates.py group --field --swift-reconnect --video-encoder videotoolbox --reference "$long" --out "$out/swift-vt"
python3 candidates.py pacing --validation --video-encoder videotoolbox --reference "$long" --out "$out/pace-vt"
python3 candidates.py pacing --field --video-encoder videotoolbox --reference "$long" --out "$out/hold"
python3 candidates.py pacing --field --event shallow --reference "$long" --out "$out/hold-x264"
for encoder in x264 videotoolbox; do
    python3 candidates.py pacing --rate-sweep --video-encoder "$encoder" --reference "$long" --out "$out/rate-$encoder"
done
python3 candidates.py rtt --field --reference "$short" --out "$out/rtt"
python3 candidates.py rtt --field --video-encoder videotoolbox --reference "$short" --out "$out/rtt-vt"
python3 candidates.py rtt --combined --video-encoder videotoolbox --reference "$long" --out "$out/combined"
python3 score_candidates.py "$out"/*/ --combined "$out/results.csv"
python3 -m unittest discover
HARNESS_VIDEO_ENCODER=videotoolbox python3 -m unittest test_encoder
swift test
```

## Checking the isolated sender

For a separate comparison, the harness compiled the unmodified sender file from each local revision. The control was `01bb4d448` (the late-handshake fix) and the candidate was `26d541373` (one additional commit). The surrounding SRTLA client, radio simulation and media path are the same in both runs. These are sender comparisons, not full builds of each app running over cellular. The fixture removes calls to unavailable research counters and controls. Use the resulting executables only for Classic, fixed-rate setup tests. The retry behavior comes from the source file in each executable. The harness retry flag only labels its arm here.

The separate branch results file has 36 trials. With setup loss, the candidate connected on the first attempt in 12/12 runs versus 0/12 controls. Four controls eventually recovered. The other eight never delivered a verified second within their time limits. With one packet lost on a distant link, mean arrival time for verified picture and tone dropped from 15.02 to 4.07 seconds. With three consecutive lost replies, all four candidate runs delivered verified media after 4.42 seconds on average. All four corresponding controls delivered none in 24 seconds.

All 12 healthy runs succeeded. The four short-path pairs sent two setup packets per sender and showed practically identical arrival times (1.28 seconds). On the two healthy long-path pairs, retries added one setup packet per run. Mean arrival time was 3.44 versus 3.43 seconds. Five of the 36 trials exceeded 33 ms of encoder lateness. With the main experiments this gives 32 timing warnings across the 280 trials.

The candidate makes retries automatic in the Swift sender, including plain SRT. It keeps the first challenge if another induction reply arrives during the conclusion phase. The research sender accepts a changed challenge. Both stop retrying at the original five-second timeout. The isolated candidate passed 14 targeted Catalyst tests. The app builds in this round used local 27.2 deployment targets, ad-hoc signing and the C++ runtime linker flag on the command line.

```sh
pair=.build/handshake-pair
python3 build_handshake.py fix/srt-ignore-late-handshakes fix/srt-handshake-retries --out "$pair"
python3 candidates.py handshake --field --keep-media --control-binary "$pair/control" --binary "$pair/candidate" --reference "$long" --out "$out/branch"
python3 candidates.py handshake --validation --keep-media --control-binary "$pair/control" --binary "$pair/candidate" --reference "$short" --out "$out/branch-check"
python3 candidates.py handshake --event clean --keep-media --control-binary "$pair/control" --binary "$pair/candidate" --reference "$short" --out "$out/branch-clean"
python3 score_candidates.py "$out/branch" "$out/branch-check" "$out/branch-clean" --combined "$out/branch-results.csv"
```
