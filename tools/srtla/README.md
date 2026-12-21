# Moblin SRTLA harness

Run from the repository root on macOS with Xcode, Python 3.9+, FFmpeg with libx264,
ffprobe, pkg-config and libsrt. Homebrew supplies the media and build tools with
`brew install ffmpeg pkgconf srt x264`. The first build fetches Swift Collections.
No account, signing, camera, phone or public stream is needed.

See the [review of rounds 1–17](AUDIT.md) for the ranked findings,
limits of the evidence and criteria for testing on phones.

## Real video and paired field measurements

Run from the repository root. The first command downloads about 202 MB with
curl, verifies SHA-256 and prepares all four 36-second traces and three videos
in the ignored `tools/srtla/.build/field` directory. No MATLAB installation,
accounts or extra Python packages are needed.

```sh
./tools/srtla/field.py --video all
field=tools/srtla/.build/field
./tools/srtla/compare.py --video "$field/kabukicho.webm" --trace "$field/cell-fade.csv" --seconds 36 --video-kbps 6000 --out tools/srtla/report/field-kabukicho
./tools/srtla/harness.py --video "$field/greenwich.webm" --trace "$field/sat-fade.csv" --seconds 36 --abr fight --receiver patched --video-kbps 6000 --out tools/srtla/report/field-greenwich
./tools/srtla/harness.py --video "$field/shibuya.webm" --trace "$field/rtt-spike.csv" --seconds 36 --abr belabox --receiver patched --video-kbps 6000 --out tools/srtla/report/field-shibuya
```

Select `--video shibuya` (default), `greenwich`, `kabukicho` or `none` for a smaller
download. Use the same clips with `--only commute` for modeled Wi-Fi and two
cellular links. The video and network measurements were recorded independently.

### Footage and attribution

- [Shibuya Crossing, Tokyo, Japan (video)](https://commons.wikimedia.org/wiki/File:Shibuya_Crossing,_Tokyo,_Japan_(video).webm)
  by Basile Morin, [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/).
  A fixed view of a dense moving crowd, 1080p25, about 59 seconds.
- [Neo Tokyo — Kabukicho](https://commons.wikimedia.org/wiki/File:Neo_Tokyo_-_Kabukicho_-TOKYO_-_JAPAN_tour.webm)
  by Geisha Tv, [CC BY 3.0](https://creativecommons.org/licenses/by/3.0/).
  Interior movement and cuts to city streets, 1080p24.
- [Take a stroll through Greenwich Market](https://commons.wikimedia.org/wiki/File:Take_a_stroll_through_Greenwich_Market%2C_one_of_London%E2%80%99s_most_vibrant_street_markets%21.webm)
  by Step Out London, [CC BY 3.0](https://creativecommons.org/licenses/by/3.0/).
  Street-level walking with passing traffic and pedestrians, 1080p23.976.

Kabukicho and Greenwich use the first 48 seconds of the original and Commons
1080p transcode respectively, remuxed without sound. Harness runs replace audio
with a test tone and normalize video to 720p30, repeating shorter sources.
Picture comparisons start at this normalized input, which already includes
the source video's compression. Keep attribution and the applicable licenses
with excerpts and adaptations. Shibuya adaptations are under CC BY-SA 4.0.

### What the network traces measure

[Aalborg University, COMMECT, Zenodo 16919305](https://doi.org/10.5281/zenodo.16919305)
measured 5G and Starlink together while driving in Denmark. The source and
adapted trace CSVs are under [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/).
The importer reads only timestamps and measurements from the pinned MATLAB
tables. It verifies the archive digest and array headers before using the
release-specific offsets into its compressed table storage.

| Trace | Window | Observation |
| --- | --- | --- |
| `cell-fade.csv` | Upload +3085 s | 14 consecutive zero 5G readings, Starlink stays active |
| `sat-fade.csv` | Upload +3406 s | 15 consecutive zero Starlink readings, 5G stays active |
| `dual-dip.csv` | Upload +4430 s | Both dip at second 18, to 2.8 and 6.35 Mbps |
| `rtt-spike.csv` | Unix 1720433050 s | Paired ping timestamps, Starlink RTT reaches 428 ms |

The first three windows use the mobility tables in `uplink_data.mat`,
starting at Unix 1720510579 s. The filename and both UL table names indicate
upload, although the internal rate column also carries a Downlink label.
Treat this direction as the publisher's file-level designation. The observed
rates top out at 10 Mbps. They serve as replay limits and cannot establish
spare capacity. A zero rate blocks upload only. Keep whole-second test
observations, skipping fractional end-of-test samples. Preserve the common
clock and hold the last sample through probe gaps. For example, 5G is
blocked from second 10 until 27 in cell-fade, including three seconds
without a new whole-second measurement. Each `*.observations.csv` lists the
timestamps and raw values used, with no synthetic observations in the gaps.

The ping drive is separate. Upload windows use its median RTT for each link
(23.8 and 57 ms). The RTT window uses individual ping observations with
10 Mbps assumed upload per link. The last observation at or before the
window initializes each path. All four assume 20 Mbps downstream, 80 kB
queues and no additional random loss or jitter. A run longer than 36 seconds
holds the last network sample. These paired traces do not represent two
cellular carriers or Wi-Fi.

For simultaneous measurements on two commercial cellular operators, see
[ULR-MC5G](https://doi.org/10.21227/xp31-0x80) and the
[measurement paper](https://vbn.aau.dk/ws/files/851947341/Open_Access_Article.pdf).
IEEE DataPort requires authenticated access. These data are not included.

## Comparing pictures and adaptive bitrate

Compare bitrate policies on one route, or run one at a time.

```sh
./tools/srtla/compare.py --only crowd --receiver patched
./tools/srtla/compare.py --only crowd --receiver patched --mode repair --adaptive --out /tmp/repair
./tools/srtla/compare.py --only commute --video /path/to/clip.mov --video-kbps 6000 --out /tmp/commute
./tools/srtla/harness.py --only walk --abr belabox --receiver belabox-patched --out /tmp/walk --check
```

The comparison runs fixed, Fight and BELABOX sequentially. `--adaptive`
adds the experimental delay controller. `--survival` includes that controller
and all three extensions described below. `--mode` selects the same sender
policy for each run. The comparison uses the first run's lossless MKV as
the input to the other runs, verifies the
lossless source hash and identical route bytes, then writes
`report/compare/comparison.csv` with a pass flag for each policy. A failed
quality check remains a valid comparison. Open `report/compare/index.html` to
switch controllers and slide between the source and either decoded stage at
the same source timestamp. The chosen moment is the lowest transport
SSIM across the selected policies. Use the full-run metrics for averages.
To inspect a particular return to live, run
`python3 tools/srtla/review.py /tmp/links --at 53.5` on a completed
comparison. This writes `frame-1605.html` beside the original review and
selects the controller with the lowest transport SSIM at that instant.
Use the individual harness with
`--check` for a regression gate.

All `--abr` modes use the same live encoder. FFmpeg prepares a lossless
720p30 clip and AAC tone. The native helper decodes it and reconfigures x264
before each frame. Moblin's Swift controllers use the running sender's RTT,
packets in flight, send rate, latency and smoothed transport rate. Fight
updates every 200 ms, BELABOX every 20 ms. `--video-kbps` is the ceiling.
`bitrate.csv` logs requests, actual TS bytes, RTT, packets in flight and
encoder lateness. `encoded.ts` holds the exact transmitted source.
Without `--abr` the harness uses its original pre-encoded fixture.

The harness-only `--abr adaptive` samples the age of the oldest pending
packet and the sender RTT every 100 ms. It subtracts the minimum RTT over
the last 300 samples to estimate how much of the latency budget is being
consumed by queueing or missing feedback. It reduces the target under
sustained pressure and probes upward every half second when conditions
allow. The floor is 250 kbps. `adaptive.csv` records the inputs and decisions.
A lost ACK can inflate the age even with ample capacity. Compare usable
audio and video, longest impairment, end-to-end SSIM and delivery gaps
before interpreting a higher bitrate as an improvement.

### Measuring time on live video versus clips

For an external bitrate switcher, replay the same captures at several
cutoffs. The [switch route](routes/switch.csv) models walking out of Wi-Fi
coverage, fluctuating cellular capacity, then a loss of cellular service
while Wi-Fi is weak. The uplink improves at seconds 27 and 49.

```sh
./tools/srtla/field.py --video greenwich
./tools/srtla/compare.py --trace tools/srtla/routes/switch.csv --seconds 60 \
    --video tools/srtla/.build/field/greenwich.webm --video-kbps 4500 \
    --mode repair --receiver belabox-patched --recovery --out /tmp/links
./tools/srtla/switcher.py /tmp/links/{adaptive,recovery,roam,fight,belabox} --matched --out /tmp/cuts
./tools/srtla/switcher.py /tmp/links/{adaptive,recovery,roam,fight,belabox} --out /tmp/hysteresis \
    --thresholds 800 --margin-kbps 1200 --cut-seconds 1 --return-seconds 3
```

`--recovery` adds adaptive and the harness-only `--abr recovery` and
`--abr roam` variants to the comparison. Recovery uses the early collapse detector, keeps the full
video format and probes upward more quickly after three quiet samples.
Roam also adjusts the RTT baseline when the lowest RTT in the last
20 samples exceeds the 30-second minimum. The adjustment is capped
at 10% of the latency budget. This lets a cellular handoff replace an
old Wi-Fi baseline while preserving a limit on how much queueing can be
discounted. Neither controller sees the route or the switcher's thresholds.

The default simulation starts live. One full second below 800, 1000,
1200, 1500, 1800 or 2000 kbps switches to clips for the next second.
It returns after either one or three consecutive seconds at or above the
cutoff. The second example cuts below 800 and needs three seconds at or
above 2000 to return. Startup counts. An unfinished return at the end of
the recording does not count as a second cut.

The default rate counts bytes delivered by libsrt after recovery, including
audio and MPEG-TS overhead. It excludes network headers and duplicate
retries. One-second bins start at the first read. Missing trailing bins
count as zero and bytes draining after the test duration do not extend it.
The picture timeline uses the corresponding source seconds. This is an
approximation if playout is delayed or the switcher measures a different
feed or window. For older captures without arrival logs, `--basis media`
estimates the rate from received TS offsets and presentation timestamps.
Keep these results separate from receiver timing measurements.

- `switches.csv` separates clip time, active live A/V and impaired live
  time. Active slots need decoded audio, video less than 200 ms old and
  transport luma SSIM of at least 0.95. `live_ssim` compares the live
  picture with the original footage. It excludes time spent showing clips.
- `short_returns` counts returns followed by another cut in under ten
  seconds. `events.csv` gives the transition times and triggering rates.
- `--matched` checks that all sender and controller pairs ran the same
  seeds, with matching duration, latency, receiver, ceiling, source hash
  and route bytes within each seed. `matched.csv` pools time and event
  counts across seeds, weighting live SSIM by time on air.
- `seconds.csv` gives receiver kbps, active slots out of 30 and viewer
  SSIM per second. Inspect this alongside the decoded audio measurements.
  The replay simulates decisions only. It does not control OBS or play clips.

### Fight and Roam together

```sh
./tools/srtla/compare.py --trace tools/srtla/routes/switch.csv --seconds 60 \
    --video tools/srtla/.build/field/greenwich.webm --video-kbps 4500 \
    --mode repair --receiver belabox-patched --hybrid --out /tmp/combined
./tools/srtla/scenes.py /tmp/combined/{fight,roam,hybrid,blend} --out /tmp/scenes
```

These two harness-only policies run Moblin's Fight every 200 ms and Roam
every 100 ms against the same live feedback. Only the combined decision
reaches the encoder. Neither controller sees the network trace, receiver
score or scene settings. Compare them to separate Fight and Roam runs on
the same input since each decision changes the next feedback sample.

- `--abr hybrid` uses Fight while delays are high. After a quiet interval
  it probes toward the higher target, pacing increases. It cuts on sender
  drops or a rapidly aging queue and pauses increases for 400 ms.
- `--abr blend` follows Fight with a smaller boost when Roam sees extra
  capacity. After 300 ms of good feedback it can add up to 100 kbps per
  tick, limited by the target and a cap based on the Fight rate.
- In `adaptive.csv`, `bitrate_kbps` is the combined decision. The last two
  columns show the internal Fight and Roam targets. State and trigger refer
  to the adaptive side of the decision.

### Which scene would the audience see?

[NOALBS Cloud](https://docs.noalbs.com/guides/switching/) documents a LOW
scene at 800 kbps or less or RTT of at least 2500 ms. By default, no
positive bitrate triggers BRB. LOW might still show live video. Compare
both mappings with `scenes.py` above. The existing `switcher.py` sweep
remains available for custom two-state switchers.

The replay approximates a single connected OBS output, starts on the normal
scene and uses one complete second per poll. The `defaults` profile follows
the [NOALBS v2.21.3 switcher](https://github.com/NOALBS/nginx-obs-automatic-low-bitrate-switching/blob/v2.21.3/src/switcher.rs)
and [configuration defaults](https://github.com/NOALBS/nginx-obs-automatic-low-bitrate-switching/blob/v2.21.3/src/config.rs).
A change resets the retry counter. Five more matching polls confirm it.
Recovery immediately after an offline observation bypasses that delay.
The `example` profile uses the [distributed example file](https://github.com/NOALBS/nginx-obs-automatic-low-bitrate-switching/blob/v2.21.3/config.json)
with LOW at 450 kbps or 1500 ms and BRB at 400 kbps.
The [BELABOX adapter](https://github.com/NOALBS/nginx-obs-automatic-low-bitrate-switching/blob/v2.21.3/src/stream_servers/belabox.rs)
treats zero as offline. The [SRT Live Server adapter](https://github.com/NOALBS/nginx-obs-automatic-low-bitrate-switching/blob/v2.21.3/src/stream_servers/sls.rs)
uses a different rule when a publisher is present at zero bitrate.

The inputs are delivered MPEG-TS bytes and the last sender RTT sample
of each corresponding source second. Actual server sampling windows,
publisher status, OBS state and scene transitions are unobserved.
`scenes.csv` records each observation and the scene visible during that
second. `scores.csv` counts usable and impaired live time for clips on
LOW plus BRB, and for clips on BRB alone. Receiver disconnects remain
failed transport runs and cannot be scored as completed captures.

Other tools and hosts use different settings. [Enhanced IRL](https://docs.enhancedirl.com/en/my-obs/scene-switching/)
documents 300 kbps, 1500 ms and zero for offline. [TRSToolKit](https://help.trstoolkit.com/en-us/3-using-trstoolkit/17-automatic-scene-switching-what-viewers-see-when-your-signal-drops)
suggests LOW at about a third of the sending bitrate, offline at 200–300
kbps and a five-second exit delay. Those are recommendations.

### Degrading gracefully when all links slow down

The [surge route](routes/surge.csv) starts with Wi-Fi and two cellular
connections. At second 6, Wi-Fi disappears and both cellular links slow.
From seconds 10 to 15, they offer only 280 kbps combined. They recover
in stages and Wi-Fi returns at second 23. This is a modeled event.

```sh
./tools/srtla/field.py --video shibuya
./tools/srtla/compare.py --trace tools/srtla/routes/surge.csv --seconds 30 \
    --video tools/srtla/.build/field/shibuya.webm --video-kbps 4500 \
    --mode guarded --receiver belabox-patched --survival --out /tmp/surge
```

All three extensions are opt-in experiments in the harness. They only
see live sender statistics. The replay's future link capacities are hidden.

| `--abr` | Behavior added to the previous row |
| --- | --- |
| adaptive | Uses oldest pending age and recent RTT to control the video target |
| early | Detects rapidly rising age, using growing flight size, NAKs or RTT to confirm a collapse |
| ladder | Can step from 720p30 to 360p15 to 180p5 under sustained pressure |
| survival | Can stop encoding video while continuing AAC when even the lowest tier is congested |

The collapse detector requires three confirmed rising samples or four
without confirmation. Drops and a rapidly growing backlog near the deadline
can trigger an earlier cut. `adaptive.csv` distinguishes detector triggers
from bitrate changes. The controller may already be in a cooldown.

The video ladder uses both smoothed packet age and RTT inflation. An old
unacknowledged packet alone cannot turn off video. Survival attempts a
video restart after at most four seconds in audio-only mode and can
fall back again. Each video transition starts a new x264 encoder with
an intra frame. `bitrate.csv` retains one row per 30 Hz source tick. Tier
0 means full resolution, 1 means half, 2 means quarter and 3 means audio
only. A zero video target in tier 3 excludes audio and transport overhead.

All live policies use the same MPEG-TS muxer. It sends a tick's AAC frames
together, keeps the program clock running through video pauses and repeats
program tables at keyframes and at least once per second. The encoder reads
a big-endian 32-bit request per tick, with the tier in the high byte and
video kbps in the low 24 bits. Its response is a big-endian byte count
followed by whole 188-byte TS packets. Encoded timestamps have a fixed
one-second offset. Picture comparison aligns on the encoded start time.

For a separate audio budget experiment, pass `--audio-kbps 64` to the
harness or soak runner when generating the fixture. The default is 128.
The bitrate stays fixed for the entire recording. Both runs in a pair
should use identical AAC input.

### Reading audio and video results

Each completed capture produces the following evidence.

- `comparison.png` shows the input, encoded picture and receiver picture
  from left to right at the lowest transport SSIM, breaking ties by viewer SSIM.
- `quality.csv` contains per-frame luma SSIM for input versus encoded,
  encoded versus received, and input versus received. `quality.json` includes
  mean and minimum SSIM and luma PSNR from mean squared error. Null PSNR
  means the reported error rounded to zero. Higher is better.
- The receiver and encoded reference use the same encoded start timestamp.
  FFmpeg samples at 30 fps, holding frames over holes. Initial holes can
  be padded with the first decodable frame. A separate timestamp check
  counts missing frames independently of padding.
- The usable A/V percentage is a local continuity measure. Each 1/30 s slot
  needs a decoded video frame, an audio frame timestamp rounded to that
  slot and transport SSIM of at least 0.95. The longest consecutive failing
  interval is reported separately. `--check` requires all slots usable.
  Compression softness can still produce 100% continuity. Check viewer
  SSIM and the pictures too. Audio timestamps do not prove audibility.
  FFmpeg checks the test tone separately.
- `active_av_pct` also accepts a held picture less than 200 ms old, so
  scheduled 5 fps can count as moving video. `usable_pct` keeps the
  original 30 fps requirement. Both drop when video pauses for audio.
  `intentional_skips` counts omitted source slots and `lost_video_slots`
  counts scheduled video slots missing at the decoder. A held image can
  look identical on both sides of the network even during a video pause.
- `audio.tone_pct` measures decoded audio in 20 ms windows. Align the
  received samples to the source timeline, fill gaps with silence, isolate
  the 997 Hz band and count windows with RMS at or above −45 dBFS.
  `quiet_ms` and `longest_quiet_ms` include gaps at the ends. This tests
  continuity of a synthetic signal. It cannot measure intelligibility of
  speech or the behavior of a particular player's concealment algorithm.

## Receiver combinations

| `--receiver` | SRTLA | SRT |
| --- | --- | --- |
| stock | Moblin forwarding classes | Homebrew |
| patched | Moblin forwarding classes | Moblin Catalyst with SRTLA patches |
| belabox | BELABOX srtla_rec | Homebrew |
| belabox-patched | BELABOX srtla_rec | Moblin Catalyst with SRTLA patches |

`peers.sh` builds BELABOX from revision `37862da3d0c13b46956efd3f88877053293d97d6`
in the ignored build directory. The macOS port translates epoll to kqueue,
adapts byte order and clock names and binds only to loopback. The upstream
receiver remains a separate process. The patched listener links the same
Catalyst libsrt and DataChannel archives as the app and enables
`SRTO_SRTLAPATCHES`. Resolve Moblin's Xcode packages first. If needed, point
`MOBLIN_SRT_XCFRAMEWORK` at the resolved libsrt.xcframework in DerivedData.
The BELABOX bitrate controller and receiver are independent choices.

## Seeded field failures

```sh
./tools/srtla/fuzz.py --seconds 60 --links 3 --seed 601 --out /tmp/faults.csv
for policy in fight roam hybrid blend; do
    ./tools/srtla/harness.py --trace /tmp/faults.csv --seconds 60 --seed 601 \
        --video tools/srtla/.build/field/greenwich.webm --video-kbps 4500 \
        --mode repair --abr "$policy" --receiver belabox-patched --packets \
        --out "/tmp/faults-$policy"
done
./tools/srtla/scenes.py /tmp/faults-{fight,roam,hybrid,blend} --out /tmp/fault-scenes
```

For a faster check of the packet model alone, run
`cd tools/srtla && SRTLA_FUZZ_SEEDS=1000 python3 -m unittest test_fuzz`.
It varies datagram size, arrival time and direction and checks queue,
delay, drop and recovery behavior. It does not launch Swift or send video.

Choose two or three links and at least 24 seconds. Each cycle includes all
eleven fault types in seeded order. Timing, duration, severity and affected
links vary. The healthy start and final five seconds allow startup and
recovery. Reuse the generated CSV, packet seed and reference footage for
comparisons. Live packet timing and encoder output can still vary. Check
`bitrate.csv` for late frames when the host is busy.

| Condition | Modeled behavior |
| --- | --- |
| Uplink or feedback loss | Blackhole a single direction while the other can still work |
| MTU black hole | Drop datagrams larger than a link's limit, including simulated IPv4 and UDP headers |
| Radio stall | Hold upstream packets until a shared release time, then deliver them in a burst |
| Duplication and reordering | Add delayed copies of selected data packets and high propagation jitter |
| Bufferbloat | Reduce bandwidth while retaining a large queue |
| Flapping | Bring the same path up and down repeatedly |
| Shared congestion | Degrade both cellular paths together, or both available paths for two links |
| Tunnel | Remove every path simultaneously, including return traffic |
| Burst loss | Correlate losses in each direction and raise jitter |
| Unusable Wi-Fi | Blackhole Wi-Fi while its interface still appears present |

Extended traces append `mtu` in bytes, `release` in seconds from the first
media packet, `duplicate_pct` and the fault name. Zero disables each
effect. Original ten-column traces still work. In `timeline.csv`,
`held` and `duplicates` count delayed originals and extra scheduled copies.
Forwarded counts exclude those extra copies. A scheduled fault may affect
no packets if that link was already idle.

The [flap regression](routes/flap.csv) has two brief Wi-Fi returns before
a stable recovery. Use 14 seconds. A forward counts only when the packet
was queued after recovery and delivered before the next outage.
A strict `rejoined` failure is expected for the brief windows even if
the other path delivers all media. The [dead zone](routes/dead-zone.csv)
removes all three links for about 12 seconds. Use 30 seconds. A disconnect
ends the session by default. Use `--reconnect` for repeated attempts.

### Overlapping faults

```sh
cd tools/srtla
./fuzz.py --overlap --links 3 --seed 713 --seconds 30 --out /tmp/combined.csv
./harness.py --trace /tmp/combined.csv --seconds 30 --seed 713 --mode classic \
    --abr fight --video-kbps 4500 --receiver belabox-patched --out /tmp/combined
```

With `--overlap`, every incident affects at least two links. Failures
start together, at staggered times, or just before another link recovers.
A Wi-Fi fade can turn into an outage as one cellular link overloads and
the other loses its return path. On two links the cellular connection can
experience both impairments at once. Other incidents include shared tower
overload and two simultaneous return-path failures. A return-path outage
drops all feedback, including ACKs and keepalives. The overlap generator
uses its own incident mix. Omit the option for the original eleven faults.

### Address changes and NAT rebinding

```sh
cd tools/srtla
./harness.py --only clean --seconds 18 --rebind '3:a,10:b' --out /tmp/ports
ip=$(ipconfig getifaddr en0)
./harness.py --only clean --seconds 18 --rebind "3:a,10:b@$ip" --out /tmp/addresses
```

Each event changes the UDP source port seen by the receiver. An optional
`@IPv4` also changes the source IP. Supply an address already assigned to
this Mac. Choose the active interface in the second example. The sender
keeps its existing destination. Receiver-facing sockets connect only to
the loopback receiver. The old mappings discard late replies and count
them separately. No routing changes, aliases or upstream service are
required. These artifacts include local IP addresses and ports.

Use a trace link name, a zero-based link index, or `a` and `b` on unpaced
runs. Times are seconds from the first media packet, or from the start
of the first attempt in reconnect mode. Compare `rebind.csv` and
`rebind.json` with the receiver log. A registration reply or other
recognized traffic from the receiver confirms that it knows the new
mapping. A forward alone cannot establish that. A receiver response
can still be lost on the simulated return path.

`--refresh-registration` enables an experimental SRTLA sender option.
A registered link checks for silence every 250 ms. After at least twice
its measured RTT and at least 350 ms with packets pending, or 1500 ms
when idle, it sends a registration for its existing group. Retries are
limited to one per second. The normal five-second timeout still applies.
The option defaults off in the app and harness. The sender never sees
the fault schedule. Compare otherwise identical runs with this flag
off and on, including a healthy control.

### Automatic reconnect and verified media recovery

```sh
cd tools/srtla
./harness.py --trace routes/dead-zone.csv --seconds 30 --reconnect \
    --mode classic --abr fight --receiver belabox-patched --out /tmp/recovery
head -4 routes/dead-zone.csv > /tmp/healthy.csv
./harness.py --trace /tmp/healthy.csv --seconds 30 --reconnect --abr fight \
    --rebind '4:wifi,4:5g-a,4:5g-b,17:wifi,17:5g-a,17:5g-b' \
    --refresh-registration --receiver belabox-patched --out /tmp/move
```

Use a single trace and full-frame live encoding. Supply `--video` for
local footage or `--reference` for matched comparisons. The harness
models [Moblin's five-second retry](../../Moblin/Various/Model/ModelStream.swift)
and [six-second SRTLA connection timeout](../../Moblin/Various/Media.swift).
`--retry-delay 1` tests a shorter wait between attempts. Use classic for
the normal sender behavior. Repair and other opt-in modes change link
selection and registration. Ordinary harness runs retain their existing
startup behavior.

To vary outage length while retaining the same staggered return, shift
the three recovery rows of the dead-zone trace together. The original
outage begins at 5.37 s and lasts 12.03 s.

```sh
cd tools/srtla
for gap in 5 10 12 30 60; do
    awk -F, -v OFS=, -v gap="$gap" 'NR > 1 && $1 >= 17.4 { $1 = $1 + gap - 12.03 } 1' \
        routes/dead-zone.csv > "/tmp/gap-$gap.csv"
    for delay in 5 1; do
        ./harness.py --trace "/tmp/gap-$gap.csv" --seconds "$((gap + 20))" \
            --reconnect --retry-delay "$delay" --abr fight --mode classic \
            --receiver belabox-patched --video-kbps 4500 --out "/tmp/gap-$gap-$delay"
    done
done
```

Each retry starts fresh sender and receiver processes. The trace clock
keeps running through setup, disconnects and retries. The live encoder
seeks to the current source frame and begins with a fresh keyframe.
Earlier address changes carry over without firing again. A port change
during a disconnected interval has no live mapping to move. A new
session always uses new sockets. Each attempt has separate logs and
media under `attempt-N/`. Use the attempts listed in `recovery.json` for
the current run.

`verified_s` counts source frames where decoded pixels match the local
encode, a 997 Hz audio tone is present above -45 dBFS and the receiver
logged the frame. The timeline includes initial connection and retry
gaps. For each interval with every uplink down, recovery time starts
when the first uplink returns. It ends at receiver delivery of the
first frame in one continuous second of verified A/V with no arrival
gap over 200 ms. Only fresh source frames within that recovery window
qualify. This includes SRT latency and excludes OBS decoding and scene
transitions. The recovery check requires a verified return in each
window, a drained final attempt and one verified second in the last
two seconds. A passing recovery check can still include severe gaps.
Inspect frame totals and the longest unverified interval separately.

This exercises real local UDP sockets, SRTLA and SRT, with simulated
radio conditions. The receiver is restarted on each full retry, so
stale server groups across sessions are outside this model. DHCP,
carrier NAT behavior, OS interface callbacks, captive portal login,
DNS, physical radios, background suspension and encoder thermals still
need device validation. The seeded distribution deliberately
overrepresents faults and cannot estimate their frequency in the field.

### Matched candidate batches

Run the four short comparisons from this directory. Use a fresh output
directory for each batch. These commands use the local references from
the earlier runs. To create replacement fixtures with the same durations,
use the reference preparation instructions in [round 18](ROUND18.md).

```sh
./build.sh live
./peers.sh belabox-patched
python3 candidates.py handshake --out report/retest/handshake --reference report/round6/greenwich-14.mkv
python3 candidates.py group --out report/retest/group --reference report/round6/greenwich-17.mkv
python3 candidates.py pacing --out report/retest/pacing --reference report/round10/kabukicho-24.mkv
python3 candidates.py rtt --out report/retest/rtt --reference report/round6/greenwich-14.mkv
python3 score_candidates.py report/retest/{handshake,group,pacing,rtt}
```

Append `--validation` and change the output path to run 12 fresh cases
per suite. For the RTT suite, `--interaction` instead crosses retries
on and off with Fight and calibrated Fight over 24 cases.
Use `--jobs` to opt into concurrent runs. Avoid builds during
capture and check the maximum encoder lateness in `trials.csv`. The
runner reuses the built sender and peers and saves their hashes and
the shuffled design in `plan.json`. Use `--binary` for a separate Swift
release executable. A single run's `command.json` includes the resolved
paths. Keep these local. Score only after all commands finish.

The scorer checks case coverage, source identity within the batch,
requested setup losses, group change, transport flags and analysis
errors. It keeps failed recovery checks in the CSV. Blank timing values
mean no verified return was observed. Do not rank missing media as
a zero-second startup. Compare clip and live totals for single-session
cases only, since the switcher resets on a new session.

### Repeated faults, hardware video and combined runs

[Round 19](ROUND19.md) documents the field profiles and matched comparisons. Pass
`--field` to a candidate suite to run those cases. Use `--event` to keep all arms
of one named event. For pacing, `--rate-sweep` compares the 1.5× rate with
two hold budgets at 1.2×. The RTT suite accepts `--combined` for the
handshake, group, pacing and controller interaction test.

In the individual harness, repeat `--expire-group SECOND` in increasing
order to replace the entire receiver several times. A single-link change
accepts one time. Add `--swift-reconnect` to `--smart-reconnect` to use the
Swift timer and Network framework prober. Each successful window needs
a fresh verified second of picture and tone. The report lists each
`receiver_returns` entry and per-attempt probe decisions.

The live encoder defaults to x264. `--video-encoder videotoolbox` requires
a verified Mac hardware H.264 session and a full-frame live controller.
Select a separate native executable with `--encoder-binary`. The paced
sender accepts `--pacing-rate MULTIPLIER`, `--pacing-hold-ms MS` and
`--deadline-drain` with `--keyframe-pacing`. Fixed hold cannot exceed
half the SRT latency. Drain can extend the actual packet age to twice
the budget plus scheduler delay.

### Testing congestion and receiver recovery together

[Round 20](ROUND20.md) compares startup RTT calibration with a fallback to
standard Fight, and compares continuous burst pacing with pacing that waits
for sustained acknowledgements. Run `candidates.py rtt --safeguards` or
`candidates.py pacing --safeguards` with a reference and output folder.
Add `--combined` to the RTT suite for handshake loss and a receiver restart.
For pacing, `--adaptive-walk` runs the same walk with fixed bitrate and Fight.
Use `--shared-seed 2201` to hold radio randomness constant across latencies.

Single runs accept `--abr guarded-fight` and `--conditional-pacing`. The latter
needs `--keyframe-pacing --pace-bursts` and excludes other pacing overrides.
After a live build, `python3 check_reconnect.py` tests stopping and restarting
the Swift supervisor with delayed and duplicate UDP replies. The
[handshake draft](HANDSHAKE_DRAFT.md) describes the separate sender comparison
and how to render its receiver footage from saved round 19 trials.

## Short setup and receiver failure experiments

```sh
cd tools/srtla
head -4 routes/dead-zone.csv > /tmp/healthy.csv
./harness.py --trace /tmp/healthy.csv --seconds 14 --reconnect --abr fight \
    --receiver belabox-patched --drop-setup conclusion-reply --retry-handshake \
    --out /tmp/handshake
./harness.py --trace /tmp/healthy.csv --seconds 17 --reconnect --abr fight \
    --receiver belabox-patched --expire-group 3.5 --adaptive-registration \
    --recover-group --smart-reconnect --out /tmp/expired
```

All policies are opt-in. Repeat the first example without `--retry-handshake`
for a control. For the second, keep adaptive registration on both sides
and remove `--recover-group` and `--smart-reconnect` from the control.
Use separate output directories and the same `--reference` for comparisons.

- Each `--drop-setup` consumes one otherwise forwarded packet across all
  attempts. Choose `probe`, `no-group`, `create`, `created`, `join`, `joined`,
  `induction`, `induction-reply`, `conclusion` or `conclusion-reply`. Repeat
  the flag to drop successive packets. Each attempt logs direction, link,
  message and loss reason in `setup.csv`. An unused injection fails the check.
- `--retry-handshake` retries induction after 250 ms. For the first conclusion
  retry, wait twice the measured induction RTT bounded to 250–500 ms, or
  250 ms after an ambiguous induction. Subsequent waits are 500 ms and
  then one second. The five-second deadline still starts at induction.
  Duplicate challenges cannot restart the timer. A different cookie or
  peer gets a new conclusion. Late replies after stop or connection are
  ignored in both arms.
- `--adaptive-registration` replaces fixed refresh. Outstanding packets
  trigger a probe after at least 250 ms of silence and twice RTT plus 50 ms.
  Idle paths wait at least 1.5 s. Retries back off to four seconds. A rejected
  refresh removes that path from media scheduling until confirmation.
  Startup also retries probes, joins and one group creation on its original
  socket. If BELABOX has already allocated the group and rejects that retry,
  the attempt ends early so the supervisor can reconnect with fresh sockets.
- `--expire-group SECOND` switches all paths to a second BELABOX process
  with empty state behind the same relay. This models receiver state loss
  independently of its timeout. Add `--expire-link wifi` to route only Wi-Fi
  to that process while cellular paths keep the original group. This variant
  requires a named trace link and excludes `--rebind`. The check fails if
  the switch never occurred after a successful registration.
- `--recover-group` ends the attempt early when all enabled registered
  paths report an unknown group within ten seconds. It ignores the first
  two seconds and clears evidence on registration or SRTLA acknowledgments.
  It enables adaptive registration unless fixed refresh was selected.
- `--smart-reconnect` replaces the fixed wait with random-group registration
  probes to the local BELABOX receiver. A no-group reply through both
  simulated directions permits a new attempt. Probes start immediately,
  then after 250 ms, 500 ms and every second up to a five-second fallback.
  The supervisor records the responding link, probe count and wait in
  `recovery.json`. This policy runs in the harness only. A successful
  probe establishes control connectivity and says little about capacity.

### High-latency recovery

The 14-second synthetic traces in this section exercise two distinct
failure patterns. Use the same lossless reference and seed for each pair.
For example, run the following from the repository root on a Mac with a
local IPv4 address on en0. Change the interface if needed.

```sh
cd tools/srtla
ip=$(ipconfig getifaddr en0)
changes="3:wifi,3:5g-a@$ip,3:5g-b,9:wifi,9:5g-a@127.0.0.1,9:5g-b"
./harness.py --trace routes/latency-high.csv --seconds 14 --reconnect \
    --receiver belabox-patched --mode classic --latency 1000 --abr fixed \
    --video-kbps 4500 --adaptive-registration --rebind "$changes" --seed 7 \
    --out /tmp/latency-control
./harness.py --trace routes/latency-high.csv --seconds 14 --reconnect \
    --receiver belabox-patched --mode classic --latency 1000 --abr fixed \
    --reference /tmp/latency-control/reference.mkv --video-kbps 4500 \
    --rapid-registration --rebind "$changes" --seed 7 --out /tmp/latency-rapid
```

- `latency-high.csv` has 210, 285 and 375 ms round trips and 30–55 ms
  jitter. The two simultaneous changes also exercise BELABOX's eight
  connections per group when stale mappings still occupy slots.
  Try seeds 7, 38 and 107. For a second set, change the target to 1500,
  move the changes to 3.6 and 8.35 seconds and try seeds 23, 71 and 131.
- `latency-mixed.csv` combines Wi-Fi loss, cellular degradation and
  staggered recovery. Use `--mode retry` with both policies and
  `--rebind "3.35:5g-a@$ip,3.8:5g-b,7.1:wifi,9.3:5g-b,10.7:5g-a@127.0.0.1"`.
  Try seeds 14, 67 and 95. Retain the same mode for each pair to isolate
  the effect of registration timing.

`--rapid-registration` uses adaptive registration with a shorter wait for
active links. When the measured link RTT reaches 125 ms and packets are
outstanding, 100 ms without feedback can trigger a registration. Replies
can arrive in quick succession even on a long path. To bound control
traffic, probes are separated by at least the greater of 300 ms and RTT
plus 100 ms, with exponential backoff on continued silence. Healthy but
jittery links may send extra registrations. Compare join counts in
`attempt-N/setup.csv`.

Add `--resume-repair` to test replay on registration confirmation after
at least 180 ms of SRT silence. It gives retransmissions preference for
confirmed links and queues previously unretried packets at least one RTT
old that have an estimated half RTT plus 30 ms left before playout. It
runs at most once per second and stops adding packets when the retransmit
queue reaches 128. This can consume scarce uplink capacity.

To limit the replay burst, use `--rapid-registration --paced-replay` in
place of `--rapid-registration --resume-repair`. The paced policy uses
the same age window and keeps at most 128 candidates. It starts with
eight packets of credit and refills at 25% of the lower of two rates,
the sender's pending packet rate and a smoothed count of newly acknowledged
packets per second. It samples acknowledgements over at least 400 ms.
This estimates recent throughput across the bond. It cannot measure spare
bandwidth on an individual link. The policy yields to queued retries
and a growing live queue, skips acknowledged or retried packets, expires
late ones and cancels the plan on a NAK. `paced_replay_stats.released`
counts packets queued for replay. Actual retransmissions also include
normal SRT loss repair.

To test a two-second keyframe interval, add `--keyframe-seconds 2` to
both live encoder runs. The harness defaults to one second. Add
`--recovery-keyframes` to just the candidate. This requests an H.264
IDR when an SRT acknowledgement advances after at least 300 ms without
progress. Before processing that acknowledgement, the oldest pending
packet must be at least 300 ms old, at least 60% of the playout latency,
and at least 150 ms older than the measured RTT. Requests are at least
one second apart. No simulated link events or receiver checksums are
available to the trigger. This can spend bandwidth even when normal
retransmission would have repaired all the damage.

In `bitrate.csv`, `keyframe_requested` marks a request sent to x264
and `keyframe` marks actual output, including scheduled keyframes.
Reduced frame rates can defer a request to the next video frame.
In `recovery.json`, compare each attempt's `keyframe_requests`,
`keyframes` and `verified_video_keyframes` by source frame number.
The last list requires the received picture to decode identically to
the sender's encoded picture. Check `post_start_unverified_s` separately
for audio and video together. These switches leave the phone's encoder
and default sender behavior unchanged.

For adaptive encoding, compare `--abr fight` and `--abr calibrated`.
The harness uses the same Fight controller and cadence. For its first
five updates when the two-step SRT handshake took at least 300 ms,
calibrated mode uses half the handshake time, capped at 250 ms, as a
lower bound on the RTT sample. `--abr seeded` tests just the first update.
A retry invalidates the combined measurement. Both modes can use a
clean induction RTT if only conclusion was retried. After a retried
induction, they use reported RTT. Check the first Fight sample and retry
count in `attempt-*/stream.log`. Keep a fixed-rate
comparison to distinguish transport gains from reduced offered load.

In `recovery.json`, `startup_s` is the first encoded source frame's time.
`post_start_unverified_s` counts missing or unverified source time from
there to the end, including any reconnects. `interruptions` merges gaps
separated by less than 30 good frames. Each span includes short good
islands while its missing frame count excludes them. End frames are
exclusive. A frame may fail both video and audio checks. Per-attempt
`encoded_ts_kbps` includes the multiplexed audio and container overhead.
`arrival_bytes_per_second` uses one-second buckets from first delivery.

The recovery check also requires a fresh verified second after each group
of fired address changes, before the next group. Changes scheduled less
than a second apart form a group. `rebind_recoveries` measures delivery
delay from the last scheduled change in each group, including normal SRT
buffering. A final change less than a second before the trace ends leaves
too little media to pass. Use the separate blackout results for outages
and the receiver logs to check individual path recovery.

### Recovery under load

Use the high-latency commands above with the same reference, seed, mode,
registration and keyframe interval in each comparison. Start with one
change per run. These experiments are opt-in.

- Compare `--capacity-replay` with `--paced-replay` and with rapid
  registration alone. The extra gate discards the rest of a replay plan
  when the send queue is at least 20 ms old, acknowledgements cover less
  than 90% of offered packets per second, or RTT has risen by at least
  the greater of 40 ms and half the recent minimum. It requires a rate
  sample before learning the minimum and withholds replay without enough
  feedback. The estimate covers the entire bond. A single returning link
  can still have much less capacity. Check `paced_replay_stats.withheld`
  and `released` in each attempt. A run with zero planned packets never
  tested the gate.
- Compare `--settled-keyframes` with `--recovery-keyframes` using
  `--keyframe-seconds 2` for both. The first advancing acknowledgement
  after a qualifying stall arms the request. The sender waits for a
  window of progress lasting one RTT, clamped to 250–600 ms. Another
  gap of at least 300 ms restarts that window. The oldest pending packet
  must be below the stall threshold or at most half the peak age.
  After twice the playout budget, clamped to 1.5–3 s, only the progress
  and spacing checks remain. Requests are at least two seconds apart.
- Compare `--abr rebound` with `--abr fight` and `--abr calibrated`.
  Rebound is a separate harness controller. It ignores startup RTT
  samples for the first five 200 ms ticks. It measures delay above a
  rolling RTT minimum, pending packet age above current RTT, retransmit
  pressure and new sender drops. After congestion it pauses growth,
  then probes faster when feedback stays quiet. Its transport rate
  estimate uses sent bytes and can include retries. Compare delivered
  rate, clip time and verified A/V together.
- Compare `--abr surge` with `--abr rebound` using the same keyframe
  settings. After a severe rate cut, Surge watches for falling packet
  age or a quiet queue. It avoids another cut while the backlog drains
  and the target is already well below the measured send rate. After
  two quiet samples it can take a larger step toward 85% of the earlier
  rate. It waits for feedback before taking another step. A new cut
  cancels the fast climb. Retries can inflate the send rate, so check
  packet loss alongside the time spent on clips.
- Compare `--hybrid-keyframes` with `--recovery-keyframes` under the same
  controller. After a qualifying stall it requests a fresh picture
  immediately if pending age plus one RTT leaves 100 ms of the playout
  budget. Otherwise it waits for the backlog to drain. The deadline is
  the smaller of one RTT and a third of the playout budget, clamped to
  150–400 ms. Even at the deadline it requires another advancing ACK
  less than 300 ms after the previous one. Requests are at least two
  seconds apart. Check `keyframe_stats` against the requested, encoded
  and verified frame numbers. The encoder can coalesce requests.
- Compare `--rapid-registration --link-replay` with rapid registration
  alone and with `--capacity-replay`. At re-registration the sender
  samples the returning path's delivery rate, keepalive RTT, minimum
  RTT and free window in packets. Only an SRTLA ACK received on that
  path for a packet still in flight counts toward its rate. A gap over
  three RTTs or one second, whichever is longer, invalidates the rate.
  Missing feedback, a full window or excessive RTT inflation suppresses
  replay. Free window space limits the initial burst. The pacing rate
  also accounts for delivery and free slots per RTT. This is a snapshot
  that limits extra traffic. The normal scheduler still picks the path
  for each retransmission.

The synthetic `latency-squeeze.csv` trace starts with Wi-Fi and two
cellular paths. At 3.5 s Wi-Fi disappears and total uplink capacity falls
to 1.45 Mbps. Cellular capacity recovers at 7.5 s and Wi-Fi returns at
10 s. Using 20 seconds gives the switcher time to return after the fault.

```sh
cd tools/srtla
for abr in fight calibrated rebound; do
    ./harness.py --trace routes/latency-squeeze.csv --seconds 20 --reconnect \
        --receiver belabox-patched --mode classic --latency 1000 --abr "$abr" \
        --rapid-registration --video-kbps 4500 --keyframe-seconds 2 \
        --seed 89 --out "/tmp/latency-squeeze-$abr"
done
```

For each drained attempt with media, `recovery.json` includes a
`switcher` simulation starting live on the first receiver read. It
counts full seconds remaining from the first delivered source frame,
excludes the final partial second and pads missing bins with zero.
Each policy cuts after one second below threshold and returns after
three consecutive seconds at or above its return threshold. State
changes take effect the next second. The four equal cut and return
thresholds are 800, 1200, 1500 and 2000 kbps. A fifth cuts below 800
and requires 2000 to return. These are comparison settings. The model
resets between attempts, so it excludes downtime between disconnected
sessions. A bitrate-based switcher can stay live during corrupted video.
The `verified_live_frames` and `unverified_live_frames` counts apply
the simulated live state to the corresponding source seconds from the
first delivered frame. This assumes steady playout. Use
`post_start_unverified_s` for damage across the full recording.

### Comparing recovery with paired inputs

Use a fresh output directory for each set. This example replays a recorded
5G fade and an overlapping Wi-Fi and cellular failure on the same walking
footage. Run from `tools/srtla`. The two seeds distinguish the traces.

```sh
./field.py --video greenwich
out=$(mktemp -d)
./fuzz.py --seconds 24 --links 3 --seed 587 --overlap --out "$out/overlap.csv"
for abr in rebound surge; do
    for seed in 121 587; do
        trace=.build/field/cell-fade.csv
        seconds=36
        if [ "$seed" = 587 ]; then
            trace="$out/overlap.csv"
            seconds=24
        fi
        ./harness.py --video .build/field/greenwich.webm --trace "$trace" \
            --seconds "$seconds" --seed "$seed" --reconnect --receiver belabox-patched \
            --video-kbps 4500 --latency 1000 --abr "$abr" --rapid-registration \
            --keyframe-seconds 2 --recovery-keyframes --out "$out/run-$abr-$seed"
    done
done
./compare_recovery.py "$out"/run-* --out "$out/paired.csv"
```

The comparison checks the trace bytes, source hash, timing, receiver,
address changes and setup faults per seed. Each policy must have exactly
one run per seed. Include trials that failed the recovery check. Each CSV
row pools one policy at one threshold pair, weighted by measured time.
`verified_av_s` covers the full source timeline. `verified_live_pct` uses
only the switcher's complete seconds. Check `measured_attempts` and
`measured_s` against total attempts and source duration before interpreting
a high percentage. Disconnected intervals can fall outside these bins.

### Testing weak returns and complete outages

Run from `tools/srtla`. These synthetic routes use the same timeline on
every run. The seed varies the packet-level losses and jitter.

| Trace | Length | Failure |
| --- | ---: | --- |
| [partial-cell](routes/partial-cell.csv) | 20 s | Wi-Fi and 5G. Cellular drops at 5.6 s, returns at 1.2 Mbps, improves to 4.5 Mbps for 1.4 s, then falters and drops again at 12.1 s. |
| [partial-bond](routes/partial-bond.csv) | 20 s | Same cellular events plus congestion on Wi-Fi and the second 5G path. Combined capacity falls to 5.4 Mbps. |
| [zero-to-ten](routes/zero-to-ten.csv) | 24 s | Wi-Fi and two cellular paths fall from 10 Mbps through 8, 6, 4, 2, 0.8 and 0.25 Mbps. All paths go down from 10 to 11.5 s. The first path returns at 0.4 Mbps. Combined capacity reaches 10 Mbps again at 17.5 s. |

A zero in the upstream column drops packets. Keep the encoder running
through the outage. Video targets exclude the audio, transport headers
and retries, so even a steady 10 Mbps uplink can be too small for a
10 Mbps video target.

```sh
./field.py --video kabukicho
out=$(mktemp -d)
for rate in 500 800 1200 2000 4000 6000 8000 10000; do
    for latency in 600 1000 2000; do
        ./harness.py --trace routes/zero-to-ten.csv --seconds 24 --seed 777 \
            --video .build/field/kabukicho.webm --video-kbps "$rate" --latency "$latency" \
            --reconnect --receiver belabox-patched --mode retry --abr surge \
            --rapid-registration --keyframe-seconds 2 --recovery-keyframes \
            --out "$out/run-$rate-$latency"
    done
done
./compare_recovery.py "$out"/run-* --grid --out "$out/grid.csv"
```

With `--grid`, the target and playout latency are part of the policy.
Each setting must cover the same seeds, sources and traces. Without
`--grid`, mismatched targets or playout latencies for the same seed
fail the comparison. The receiver mean, peak and zero-delivery counts
use the switcher's complete one-second windows, including time on clips.
The peak is a one-second MPEG-TS arrival rate. Buffered packets can arrive
together. Inspect `attempt-1/bitrate.csv` for the actual encoder requests.
Use `--abr fixed` to hold the encoder target constant.

### Separating retransmission routing from replay

Keep the same seed, mode, rapid registration, playout budget and keyframe
options for each row. Use `--packets` to keep per-sequence evidence.

| Extra flags | Prefer confirmed paths for retransmissions | Speculative replay |
| --- | --- | --- |
| `--no-confirmed-retries` | No | Off |
| `--confirmed-retries` | Yes | Off |
| `--no-confirmed-retries --link-replay` | No | Per-link |
| `--confirmed-retries --link-replay` | Yes | Per-link |

Omitting both confirmation flags preserves the previous behavior. Enabling
registration repair or replay then enables the preference as well. A path
awaiting a registration reply remains a fallback when better paths are
unavailable. The preference applies to retransmissions only. Check
`paced_replay_stats` before crediting any improvement to extra packets.

Two further options can be tested independently with `--mode retry`.

- `--early-failover` sets a path aside after at least three reported
  losses and silence lasting at least one RTT plus 50 ms, with a 100 ms
  minimum. The default is ten losses and two RTTs with the same minimum.
  Receiving a keepalive or SRTLA acknowledgement clears the loss count.
- `--low-delay-retries` weights the retransmission path score by up to
  six times for RTTs below 300 ms. Unknown RTT gets no boost. This can
  concentrate traffic on an already busy low-latency path.

For the mixed handoff, inspect `rebind_recoveries[].diagnosis`. The
window from 9.3 to 10.7 s covers source frames 279–320. A full second
of verified media must start by frame 291, with no arrival gap over
200 ms. The report gives the best continuous run and the first stable
return if the next address change were ignored. The strict check still
uses the original window. With packet logging, a failed window also
lists missing packets first sent from two seconds before the change group
through the end of the window. A retry sent before path recognition or
within 500 ms of path retirement is a timing clue. The logs cannot prove
where an individual forwarded packet was lost.

### Walking with a second phone

Use these 24 s routes for a walking stream. Each phone has its own
0–10 Mbps cellular uplink. The primary phone uses cellular directly.
Its other path goes over local Wi-Fi to a second phone and then over
that phone's cellular connection. The reverse path crosses those hops
in the opposite order. The optional third phone uses its own relay path.

- [walk-carriers](routes/walk-carriers.csv) keeps the hotspot's cellular
  service strong through the primary phone's first tower handoff.
- [walk-shared](routes/walk-shared.csv) limits both cellular links together
  to model shared congestion. The limits are per-phone allocations on
  a common schedule. The test does not implement a tower scheduler.
- [walk-moblink](routes/walk-moblink.csv) adds a third phone with separate
  local and cellular conditions. The relay is modeled at the packet level.
  Moblink discovery and shared Wi-Fi airtime are outside this model.

From `tools/srtla`, use the same video and rebind schedule on every run.
The shell example needs a local IPv4 address on en0. Address changes
happen at the relay. The phones, radio technologies and tower handoffs
are simulated. No live carrier data is required.

```sh
./field.py --video kabukicho
out=$(mktemp -d)
ip=$(ipconfig getifaddr en0)
./harness.py --trace routes/walk-carriers.csv --seconds 24 --seed 1301 \
    --video .build/field/kabukicho.webm --video-kbps 8000 --latency 2000 \
    --rebind "4.65:phone@$ip,11.3:hotspot@$ip,15.6:hotspot@127.0.0.1,16.4:phone@127.0.0.1" \
    --receiver belabox-patched --reconnect --mode retry --abr surge \
    --rapid-registration --keyframe-seconds 2 --recovery-keyframes --packets --out "$out"
```

In a standard trace, pair a link such as `hotspot` with `hotspot.wifi`
to add a serial local hop. Use the base link name for address changes.
Each hop has a separate rate, queue, propagation delay, jitter and burst
loss process per direction. The handoff to the second queue preserves FIFO
order and evaluates that hop at the arrival time. The logical path is
down if either uplink is down. Check `attempt-1/hops.csv` for the individual
hop decisions, including control traffic. The packet and timeline files
still refer to the end-to-end logical link.

In all three traces Wi-Fi drops at 7 s while the tethered phone has
10 Mbps of cellular capacity. At 10.7 s the cellular uplink drops with
healthy local Wi-Fi. Both primary uplinks go dark at 14.3 s on entering
a building. The tethered phone returns at 15.6 s, followed by the primary
phone at 16.4 s. The optional relay comes back at 16 s. For stationary or
vehicle testing, the recorded 5G and Starlink routes remain available.

#### Separating local Wi-Fi from upstream trouble

Add `--hotspot-probes` to the walking command. The harness writes
`attempt-1/hotspot-2.csv` for the second path and `hotspot-3.csv` for a
tethered third path. The number is the one-based position in the trace.
After each run the harness replays the offered bytes in `hops.csv` through
separate copies of the radio queues. Every 100 ms it models two 64-byte
echo requests and their replies. One goes to the local phone and the
other through that phone to the far end. Each leg enters its queue when
it arrives, even when cellular delay reorders it against a local echo.
These probes consume capacity in the replay only. They never reach
the network or feed back into the sender.

Read `wifi` and `upstream` together. The classifier sees only reply times.
Local RTT of at least 45 ms is slow. An extra 150 ms over the local RTT
is slow upstream. A `down` at 300 ms locally or 450 ms end to end means
no sufficiently fresh reply. A full queue can produce the same result
as lost service. Ages refer to the send time of the latest answered
probe. Upstream is unknown when Wi-Fi is impaired or until fresh evidence
or a timeout after local recovery. A healthy local reply can narrow the
fault to somewhere beyond the phone, including the remote server.
The harness does not establish which carrier failed.

### Sweeping SRT latency on changing uplinks

From `tools/srtla`, generate a 24-second walk with two or three links.
The link rates sum to at most 10 Mbps. Each seed changes the link shares,
fade order, RTT, jitter, loss, burst size, queue size, blackout duration and
return order. Capacity changes in half-second steps. Links return one second
apart, and the first one back briefly drops again. The end is stable at
10 Mbps. This is a synthetic stress test. To use recorded throughput instead,
substitute `.build/field/cell-fade.csv` and 36 seconds.

```sh
./field.py --video kabukicho
out=$(mktemp -d)
for seed in 1201 1202; do
    ./fuzz.py --journey --links "$((3 - seed % 2))" --seconds 24 --seed "$seed" --out "$out/$seed.csv"
    for ms in 1000 1500 2000 2500 3000 250 500 750 4000; do
        run="$out/run-$seed-$ms"
        ./harness.py --trace "$out/$seed.csv" --seconds 24 --seed "$seed" \
            --video .build/field/kabukicho.webm --video-kbps 8000 --latency "$ms" \
            --reconnect --receiver belabox-patched --mode retry --abr surge \
            --rapid-registration --keyframe-seconds 2 --recovery-keyframes \
            --packets --out "$run" || test -s "$run/recovery.json" || exit 1
    done
done
./compare_recovery.py "$out"/run-* --latency-sweep --out "$out/latency.csv"
```

Check every run's attempt status. A failed recovery check still produces a
report and belongs in the comparison. Use the same seeds for every setting.
`--latency-sweep` groups by latency and checks the target, trace, source
hash, receiver and rebind schedule within each seed. Different seeds may
use different video targets. In that case the pooled target column is blank.
Use `--grid` for a full crossing of bitrate and latency. Each run's
`p95_ms` measures packet enqueue to receiver read, including the SRT buffer.
`mean_attempt_p95_ms` averages those percentiles across attempts. It excludes
camera capture, encoding and player delay. Compare equal sets of traces and
inspect startup time, post-start damage, time on clips and strict recovery
separately. A pass can include a long glitch before the clean tail.

### Testing recovery strategies independently

Start with the command above. Keep the 2 s keyframe interval, immediate
recovery keyframes, rapid registration and retry routing for each variant.
All new controls are opt-in. The app defaults are unchanged.

| Change | Behavior | Evidence |
| --- | --- | --- |
| Add `--second-chance` | On stalled ACKs, repeated loss or re-registration, reconsider previously retransmitted packets with time left before playout. At most one extra retry per packet, four per event and eight in a burst, refilling at 16 per second. | `second_chance_sent` only counts extra sends. Registration replay and confirmed routing remain independent. |
| Add `--gradual-rejoin` | On a previously productive path, limit outstanding probes after stalls or re-registration. Start at 12 and grow toward 24 and 48 with fresh path ACKs. Repeated failures slow recovery. Keep the path available if every alternative is stalled. | `rejoin_stats` counts activations, evidence, completions and individual deferred selections. |
| Add `--second-chance --priority-retries` | With a live encoder, rank keyframe packets ahead of audio and then video, most urgent first within a class. Require half an RTT plus 30 ms before playout. Recheck at send time. Limit to six per event, two non-keyframe, 12 in a burst and 24 per second on refill. | `keyframe_retries` is a subset of `second_chance_sent`. Both variants use the encoder's keyframe flag and the MPEG-TS audio and video PIDs. |
| Add `--adaptive-health` | Reduce a path's score for loss under queue pressure or large RTT variation. Set aside paths with packets in flight and prolonged silence. Keep the ordinary stall checks and fallback path. | Compare per-link traffic in `timeline.csv` and retries in `packets.csv`. |
| Replace Surge with `--abr accelerated` | After a severe cut, require at least one second of low pressure and sufficient estimated send rate before a larger step. Back off after an overshoot. | Search `attempt-1/stream.log` for `ABR accelerated step` and `ABR accelerated overshoot`. |
| Replace Surge with `--abr catchup` | Keep Surge and allow a 40% step toward the prior ceiling when the one-second rate estimate lags a sustained recovery. Cap the step by the current send-rate estimate and pause to observe feedback. | Search for `ABR catchup step` and compare against `bitrate.csv`. Neither controller can observe true available capacity. |
| Add `--media-recovery` | Arm on sender drops or an overdue queue. Request a keyframe on fresh ACK progress with playout headroom. Share the one-second cooldown with ordinary recovery requests. | Compare `keyframe_stats.damage`, `keyframe_requests` and `verified_video_keyframes`. |

For the 800/2000 switcher, `switcher.media_guard` simulates an additional
receiver check after decoding. After nine consecutive missing or damaged
frames it hides the live feed until 30 consecutive frames pass. The switch
takes effect on the next frame and can only hide time the bitrate policy
would have shown. The separate `high_rate_bad_frames` count measures damage
during live seconds receiving at least 2 Mbps before this extra check.
The guard uses the encoded reference and the test tone. It cannot run on
an ordinary player without those inputs. The sender receives no feedback
from this offline analysis. A clean transport match also says nothing about
the picture quality lost during encoding.

For a paired comparison, keep `--confirmed-retries` and `--rapid-registration`
on for every policy. Run with ordinary retries, `--second-chance` and
`--second-chance --priority-retries`, then repeat each with `--gradual-rejoin`.
Use a distinct output directory for each run. Keep the same seed, source,
target, rebind schedule and route for each comparison. Priority mode also
changes the retry budget, scan depth and timing, so the comparison measures
the entire policy. Use `compare_recovery.py --latency-sweep` for paired seeds.

### Measuring a partial recovery

The walk contains two different events. At 11.3 s the hotspot gets
cellular service again. At 14.3 s all paths are down. The usual rebind
check extends until the next address change at 15.6 s. To compare the
three seconds of partial service even when an experiment removes the
11.3 s address change, use the same source-time interval on every run.

Start with the walking command above and add `--second-chance`,
`--confirmed-retries` and `--live-health`. Save each variant separately.
For a control without address rotation, remove only the 11.3 s entry from
`--rebind`. Keep the loss and queue samples. To isolate uplink capacity,
change only `up_mbps` for `hotspot` at 11.3 and 12 s to 8. To test keyframe
frequency, change `--keyframe-seconds` to 1. To test traffic pressure,
compare a 3000 kbps whole-run target with these optional limits on an
8000 kbps run, one per run.

- `--encoder-limit 10.7 13.5 2000` caps the requested video rate from
  hotspot loss until the next cellular slowdown.
- `--encoder-limit 11.3 13.5 2000` starts the same cap when service returns.

The cap applies to full-frame live encoding, from the first source frame
at or after the start up to but excluding the stop. It never raises a
request or changes controller parameters. Actual TS rate can exceed the
video cap because of frame bursts, audio and mux overhead. The cap uses
known event timing as a diagnostic control. It cannot predict an outage.

```sh
python3 recovery_window.py --start 11.3 --end 14.3 "$out" > "$out/window.csv"
```

Pass additional run directories to compare them. This tool accepts one
drained attempt per run and requires full encoder coverage of the window.
It preserves the 200 ms delivery-gap breaks in `verified_ranges`. A
sustained return requires 30 consecutive verified picture and audio slots
inside the window. A usable keyframe matches the reference and leaves
space for a second of frames. Subsequent frames can still be damaged.
With `--packets`, unrepaired counts use the time of the first send at
the relay. Overflow is a subset whose first send hit a full queue.
Columns prefixed with `session_` describe the entire receiver run.

### Testing feedback and keyframe pacing

Use the Surge walking command with `--second-chance`, `--confirmed-retries`,
`--live-health` and `--delivery-log`. Leave out `--encoder-limit`. Keep that control
and run the same seed in separate output directories with one or more of
these switches. None changes the app defaults.

- `--delivery-aware` lets Surge reduce its target when acknowledged data
  falls behind the sending rate for two ticks with congestion evidence.
  It compares against recent offered traffic to avoid treating a single
  keyframe spike as a sustained shortfall.
- `--keyframe-pacing` spreads keyframe bursts and queued traffic behind
  them in FIFO order. A 32 kB bucket refills at 1.5 times the estimated
  input rate with a 10 Mbps minimum. Repairs bypass the hold but consume
  tokens. Once a packet reaches a quarter of SRT latency or 200 ms,
  whichever is shorter, pacing stops holding it. Ordinary sender limits
  still apply. Inspect `pacing_stats` for holds and deadline releases.
  Add `--pace-bursts` to apply the same bound when the unsent queue reaches
  64 kB without a keyframe. The `otherBursts` count records these starts.
- `--emergency-cut` temporarily caps the encoder request after the Surge
  decision. A stalled queue or new drops with excess backlog can trigger
  it. The ceiling is 2 Mbps. With measurable delivery of at least 300 kbps
  the cap follows 80% of that rate, bounded to 500–2000 kbps. It never
  raises a Surge request. Five clean ticks allow a gradual release.
  The cap also starts rising after five seconds with at least two seconds
  free of new distress, or on a quiet tick after 15 seconds.
  The controller sees sender telemetry and ACKs. It has no
  access to the trace, scheduled address changes or receiver scores.

To isolate keyframe bursts, use [steady-hotspot](routes/steady-hotspot.csv)
without `--rebind` at 8000 kbps. Both cellular uplinks stay up at 10 and
9 Mbps with 80 kB queues, no injected packet loss and a separate Wi-Fi
hop for the hotspot. Compare with and without pacing at the same seed.
Count overflow in `timeline.csv` even if retransmission repairs the damage.

Both rate experiments require Surge and imply delivery logging. Pacing
requires a live encoder and the Swift sender. To measure it on its own
with another ABR mode, omit the delivery flags.

Each logged attempt writes `controller.csv` at 200 ms intervals. Subtract
the run's `epoch` from `uptime_ns / 1e9` for source time. An empty delivery
estimate means unknown. Zero means no recent acknowledgements after
startup or a prolonged unacknowledged flight. The estimate counts original
SRT data packet bytes credited by SRTLA ACKs over 500 ms. A retry can
satisfy an original sequence number once. It does not add another packet
to the estimate. ACK loss and batching affect this signal. It measures
neither spare capacity nor decoded video.

Compare `requested_bps` after Surge with `applied_bps` after the emergency
cap, then check actual encoder output in `bitrate.csv`. The counters in
the log are cumulative within an attempt. The window tool above reports
increments in the selected interval, the first cut times and the number
of ticks when the emergency cap lowered the request. Check full-session
verified live frames and damage too. A cut can protect the decoder while
making the switcher stay on clips longer.

### Measuring bitrate recovery and adaptive pacing

To reproduce the recovery comparison, start with the 24 s walking command.
Use the same reference and seed for each variant and a separate output
directory per run. Keep `--second-chance --confirmed-retries --live-health
--delivery-log --emergency-cut` on every walk. Use the same changing
addresses and leave out `--encoder-limit`. Combine one choice from each
column independently.

| Emergency release | Burst pacing |
|---|---|
| Original, no additional flags | Off, no additional flags |
| `--fast-release` | `--keyframe-pacing --pace-bursts` |
| `--fast-release --restore-peak` | `--keyframe-pacing --pace-bursts --adaptive-pacing` |

Fast release changes how quickly the emergency ceiling rises. It looks
for three stable 200 ms samples with recent RTT updates, a drained queue,
low retry pressure and acknowledged delivery at least 85% of send rate.
With unknown delivery it waits for five stable samples. The cap can double
or rise by 1 Mbps, whichever is larger. Fast steps are separated by at
least 400 ms. Another cut within five seconds suspends fast steps for
30 seconds. The original gradual release still works during this period.

Surge may still request a low bitrate after the cap lifts. The optional
`--restore-peak` experiment lets it probe toward its earlier request or
recorded peak for up to ten seconds after the last binding limit. Three
healthy samples with delivery at least 70% of the current target allow
a probe bounded by 1.6 times the current target, 1.7 times acknowledged
delivery and the previous peak. The emergency limit always applies last.

Adaptive pacing requires Surge and both burst flags. It uses the original
pacing rate as a ceiling. When positive delivery falls below 85% of send
rate it aims for 1.2 times acknowledged delivery, reserving room for new
data and repairs. Missing or zero delivery retains the original rate.
The pacer can hold packets for at most half the remaining SRT budget
after subtracting pending age, half an RTT and 30 ms. The original hold
limit still applies. Repairs bypass pacing. `controller.csv` records
the rate, hold budget and cumulative deadline releases for this mode.

Run the window tool twice to separate partial recovery from the return
to good coverage.

```sh
python3 recovery_window.py --start 11.3 --end 14.3 "$out"
python3 recovery_window.py --start 19 --end 24 "$out"
```

`first_verified_half_target_frame` is the first source frame of a full
second within the window that passes picture, tone and delivery-gap
checks with every encoder request at least half the configured target.
A blank means no qualifying second. Compare `mean_target_kbps` with
`encoded_kbps` for actual TS output. Check `fast_steps` and `restore_steps`
to distinguish lifting the cap from raising the request. Pacing columns
summarize the samples in that window. The minimum budget is the smallest
allowed hold, independent of how long a packet actually waited.

### Isolating pacing and capacity changes

Use the fast release, peak restoration and adaptive burst pacing combination
above as the baseline. Toggle each of the following flags independently.
All three are off by default.

- `--hybrid-pacing` requires `--adaptive-pacing`. It starts at the fixed
  pacing rate and hold budget. New drops activate adaptive pacing immediately.
  Otherwise congestion must build up over several samples. Fifteen calm
  samples restore fixed pacing. Check `adaptive_active` on each controller tick.
- `--smooth-deadlines` requires `--keyframe-pacing`. When normal pacing would
  leave packets queued at the oldest packet's deadline, a second token bucket
  releases some early. The hard limit and repair priority still apply.
  Compare `smooth_releases` with `deadline_releases` and queue overflow.
  Without adaptive pacing use the session counters in `pacing_stats`.
- `--capacity-probe` requires `--restore-peak`. Once near the previous peak
  or after restoration expires, sustained delivery with low backlog and
  stable RTT can justify a larger step toward the configured target.
  Fresh congestion after a step reduces the next gain and requires more
  samples. The emergency limit still applies. Check `probe_steps` and
  `probe_backoffs` before attributing a bitrate change to this option.

For a separate test of sustained recovery, substitute
[garage-exit](routes/garage-exit.csv) in the walking command and replace
the address changes with `--rebind "5.6:hotspot@$ip,6.4:phone@$ip"`.
The two 2.5 Mbps uplinks fail 200 ms apart. Both stay down for 1.6 s
before the hotspot returns at 9 Mbps and the phone follows at 10 Mbps.
Use `python3 recovery_window.py --start 6.4 --end 24 "$out"` to measure
the return after both links are available. Compare with the same seed
and reference at 1000, 2000 and 3000 ms. Keep the walking tests too.
This synthetic route deliberately removes subsequent fades.

### Live receiver alerts

`--live-health` starts a single-threaded FFmpeg decoder in parallel with
the stream. It consumes only the growing received TS. It writes decisions
as they occur to `live-health.csv` in the attempt or scenario directory.
The decoder uses the harness's 30 fps H.264 and AAC layout. The monitor
observes picture timestamps, corrupt packets, decoder errors, a 32×18
luma thumbnail and mono audio RMS. It needs no reference or test tone.
It sends no feedback to the sender and makes no scene changes.

- `uptime_ns` records when the observation was processed. `pts_us` and
  `duration_us` describe the media. A negative value means unavailable.
- `video` rows carry mean absolute luma change and `audio` rows carry RMS
  in signed 16-bit units. The low flag bit marks a keyframe and the next
  bit marks damage. `error` identifies video (1) or audio (2).
- `clock` records state changes even when packets stop. A track stalled
  for 200 ms raises an alert. Suspected prediction damage persists until
  a clean keyframe. Four near-identical pictures after motion or 40 ms
  of abrupt silence after louder audio also raise alerts. A stationary
  camera or a muted microphone can produce genuine stillness or silence.

For `--reconnect`, `live_health` in each attempt scores the latest state
available at each 30 fps deadline relative to first delivery. Startup
slots before the first decoder event count as waiting and raise no alarm.
Scoring uses verified picture and tone only after capture. It never moves
an alert back to an earlier media timestamp. The median video delay is
the observation time relative to that nominal playout clock. It includes
demux buffering, delivery variation, decoding and local polling. The
first and last frames can depend on the muxer and final decoder flush.

### Receiver-only checks

Use the received stream on its own for offline diagnosis. The default
clock is the harness's 30 fps with a one-second timestamp offset. For
other fixed-rate sources set `--fps` and `--origin`. The analyzer expects
both audio and video. Only supply `--frames` if you know the full timeline.
Otherwise it reports internal gaps and cannot infer missing ends.

```sh
python3 receiver_health.py "$out/attempt-1/received.ts" --summary
python3 score_receiver.py "$out" --controls --clear-frames 3 6 9 15 30 > "$out/receiver.csv"
```

Omit `--summary` for frame indices, inclusive intervals and audio events.
`visible` combines timestamp gaps, corruption and decoder warnings,
near-identical pictures surrounded by motion, and audio gaps or abrupt
digital silence. `impaired` also flags possible prediction damage until
the next clean keyframe. Decoder warning timestamps are approximate.
Quiet passages, genuinely still shots and encoder freezes can be ambiguous.
The tool decodes a whole capture with FFmpeg and looks ahead to identify
freezes and silence. Use short captures for this retrospective check.

The second command evaluates each alert set against verified decoded
pictures and test audio from a reconnect run. It excludes pre-encode
startup. The harness stores verified frame ranges as half-open pairs
in `recovery.json`. Older captures need the original arrival log and both
streams to reconstruct those ranges. `--controls` scans the clean encode
independently. The last columns measure the cost of hiding the live feed
after nine flagged frames at the 800/2000 setting. Compare `remaining_damage`
and `hidden_good` in frames for each wait. This replay assigns alerts to
media timestamps and excludes detection and switching latency. It does
not drive a live switcher.

## Long runs

```sh
./tools/srtla/harness.py --soak --links 3 --seconds 7200 --seed 19 --receiver belabox-patched --abr belabox --out /tmp/walk-19
./tools/srtla/harness.py --trace /tmp/walk-19/soak.csv --seconds 7200 --abr fight --out /tmp/replay-19
```

Run multiple matched seeds sequentially with one shared lossless source.

```sh
./tools/srtla/soaks.py --video tools/srtla/.build/field/greenwich.webm \
    --seconds 1800 --links 3 --seeds 19 73 --video-kbps 4500 \
    --policies repair/adaptive guarded/adaptive guarded/fight guarded/survival \
    --out /tmp/soaks-19-73
```

Use a new directory. Each policy is a sender mode paired with a bitrate
controller. The runner reverses their order on every other seed. It records
a row for each completed run in `comparison.csv` after verifying matching
source and route hashes, duration, seed, receiver, latency and bitrate target
within the group. Quality failures remain in the comparison. A transport
or measurement error stops the batch. The example runs eight real-time
sessions, about four hours plus media preparation and analysis. Shorten it
with `--seconds 75`. To replay the same fixture using an individual command,
pass `--reference /path/to/reference.mkv` and the matching `--seconds`
instead of `--video`. Keep the original file available for picture review.

A soak holds a continuous session for 15 seconds to eight hours. Two or
three independent signal walks overlap with congestion and outages, with
a recovery window at the end. The generated CSV is replayable. Live runs
also prepare and retain a lossless reference. The synthetic reference alone
uses about 7.4 GB per hour here. A camera clip can require considerably more.
Allow space for the transport files too. Quality analysis runs after capture.

## Recording a field trace

On a sender-side machine with visibility into both directions of all paths,
use an existing packet capture or a live capture interface with tcpdump
access. Supply the actual server IP, UDP port and one entry per distinct
sender address. Each entry gives a label, sender IP, assumed upload and
download Mbps, and queue budget in KB. These addresses are examples.

```sh
./tools/srtla/record.py --pcap /path/to/stream.pcap --host 192.0.2.3 --port 5000 \
    --link wifi,192.0.2.1,10,40,64 --link 5g,192.0.2.2,5,12,32 --seconds 60 --out /tmp/field
./tools/srtla/harness.py --trace /tmp/field/replay.csv --seconds 60 --abr fight --out /tmp/field-replay
```

Replace `--pcap /path/to/stream.pcap` with `--interface en0` for a live run.
The observer needs ordinary IPv4 or IPv6 UDP headers, distinct visible
sender addresses and SRTLA traffic over a common clock. A single cellular
path hidden inside another tunnel is insufficient. Capture only traffic
you control. The recorder writes aggregate measurements and a replay
estimate. No media or IPs are saved in those CSVs.

`observations.csv` gives one-second bins of offered traffic, eligible
datagrams and matching SRTLA ACKs, echoes and reply counts. `replay.csv`
estimates RTT from keepalive echoes, jitter from recent variation and
upstream loss bursts from unacknowledged sends. The last incomplete ACK
batch is excluded. Lost ACKs and retransmissions can skew estimates. A
probe with no echo, ACK or other reply marks a suspected blackout.
Capacity, queue depth and reverse loss cannot be inferred reliably here.
Replay keeps the supplied budgets and assumes zero additional reverse loss.
Adjust those fields using independent measurements. `--record` on a
harness route exercises the same observer locally with its starting budgets.

## Street tests

```sh
./tools/srtla/harness.py --irl --check
./tools/srtla/harness.py --only walk --check --out /tmp/doorway
./tools/srtla/harness.py --only commute --mode experimental --seed 19 --out /tmp/commute
./tools/srtla/harness.py --only crowd --video-kbps 1200 --out /tmp/crowd-low
./tools/srtla/harness.py --trace tools/srtla/routes/walk.csv --video /path/to/clip.mov --out /tmp/replay
```

Each route runs for 24 seconds by default. These are synthetic link budgets
for testing hypotheses. They have no measured carrier or location attribution.

| Route | Streamer's experience |
| --- | --- |
| walk | Wi-Fi weakens at the door, disappears from seconds 6–13 and returns. One 5G link carries the stream outside. The outage is long enough to trigger Moblin's relay timeout. |
| commute | A Wi-Fi hotspot and two cellular uplinks fade at different times. At second 12 all three go down together. They return after 280, 550 and 1500 ms. |
| crowd | Wi-Fi and two cellular connections congest together. From seconds 7–11 their combined upload budget is 2.05 Mbps. One return path then narrows to 80 kbps. |

Use `--check` to enforce lossless delivery. Expect failures when demand exceeds
capacity, especially on the crowd route at the default 3200 kbps video target.
Try the same route at other bitrates and SRT buffer sizes (`--latency` in ms).
Use separate output directories. Compare matching seeds, source SHA-256,
trace, mode and libsrt versions when testing a transport change. A seed fixes
the random draws per direction. Live scheduling and retransmission vary.

The default fixture is a 720p30 H.264 test card with a 997 Hz AAC tone.
`--video` loops a local clip, rescales to 720 pixels high at 30 fps and uses
the same test tone. FFprobe finds frame boundaries and decode timestamps in
the encoded MPEG-TS. The Swift driver enqueues each frame's bytes, including
interleaved audio, as a burst of up to seven TS packets per SRT message.
Keyframe size and scene complexity affect the load. The driver tracks enqueue
time by SRT sequence number outside the payload. The app's physical camera and VideoToolbox encoder are outside the harness.

For a disconnect test, run `./tools/srtla/harness.py --trace tools/srtla/routes/tunnel.csv --seconds 12 --check --out /tmp/tunnel`.
Both links disappear for seven seconds. The driver reports a failed run and
retains a partial timeline if the SRT session ends. It does not start a new stream.

## Replaying a route

Copy [walk.csv](routes/walk.csv) and replace its samples with observations.
Use synchronized timestamps, per-link available upload and download capacity,
unloaded round-trip delay and directional loss. A stream's own throughput
alone cannot tell you the spare capacity of an idle or lightly used link.

- Supply two or three distinct link names. Start each at second 0 and advance
  time within that link. Each row holds until the next sample. Fractional
  seconds are supported. Set `--seconds` beyond the final change to measure
  recovery. A longer run holds the last sample.
- `up_mbps` and `down_mbps` are independent decimal megabits per second.
  Zero blocks a direction. The trace clock starts on the first media packet.
  Registration and the initial SRT handshake use only half the starting RTT.
- Each direction has its own FIFO with a `queue_kb` limit in decimal kilobytes,
  including the packet in service and 28 bytes per IPv4/UDP header. Full queues
  drop new arrivals. Serialization respects rate changes during a packet.
  Outages discard unsent traffic. Already transmitted packets can arrive later.
- `rtt_ms` is split equally between directions. `jitter_ms` is the standard
  deviation of one-way delay noise with 60 ms correlation. Reordering is possible.
- `loss_pct` and `return_loss_pct` are target percentages for forward and
  reverse datagrams. `burst` controls loss persistence. At 1, losses are
  independent. At larger values the previous loss state persists with
  probability 1 − 1/burst, otherwise the model draws again. Lost packets
  consumed airtime. ACKs, NAKs and keepalives traverse the same queues.

## Evidence

Open `tools/srtla/report/irl/summary.md` or read `report.json`. The harness saves
the source and route traces. Pre-encoded runs include a frame schedule. Each scenario keeps received
media, transport and decoder logs and two aligned views of the run.

- `timeline.csv` counts attempted and forwarded media per wall-clock second
  and path, retransmissions, queue overflow, losses, blackouts, dropped
  control and return packets, and peak upload queuing delay. Forwarded bytes
  include headers and retransmissions. Attempts and forwards can fall in
  different seconds. Recovery time measures the first forward of a media
  packet submitted after an outage ends.
- `delivery.csv` groups unique deliveries and missing messages by source
  second. Max gap measures consecutive libsrt deliveries. P95 measures
  enqueue to delivery including the configured SRT buffer.
- `playback` in JSON counts frames decoded through errors and measures gaps
  between adjacent decoded timestamps, excluding normal frame duration.
  A separate strict FFmpeg decode fails on corruption. A decoder can conceal
  damage while keeping timestamps continuous. Neither scan models a particular
  viewer's player or detects every visual artifact.

`--check` exits nonzero for missing or changed media, delivery gaps of at
least 100 ms, p95 above the configured latency plus 150 ms, idle links,
failed rejoining, no final-half-second traffic on an available link, strict
decode errors, wrong frame count or detected silence of at least 100 ms
below −45 dB. Street tests also check audio timestamp continuity. These are
initial local regression thresholds. Build and transport errors always fail.

## Testing one-way uplink failures

The modeled [uplink route](routes/uplink.csv) blocks Wi-Fi for three seconds,
then 5G for three seconds, then Wi-Fi again. Both return paths remain open.
This matters because a broadcast SRT ACK can arrive over a link whose
upstream is completely unusable. Replay the same pre-encoded walking clip
and compare both policies.

```sh
./tools/srtla/field.py --video greenwich
for run in 1 2 3; do
    for mode in classic failover; do
        ./tools/srtla/harness.py --mode "$mode" --trace tools/srtla/routes/uplink.csv \
            --video tools/srtla/.build/field/greenwich.webm --seconds 21 --video-kbps 4500 \
            --receiver patched --out "tools/srtla/report/uplink/$mode-$run"
    done
done
```

Compare source_sha256 and the saved trace bytes before interpreting results.
Check missing messages, retransmissions, blackout counts and usable A/V
together. The per-link recovery delay measures time to first forwarded media
after the link reopens. It can increase even when viewer playback improves.
Repeat with `--receiver belabox-patched` to change the bonding receiver, or
use `--only commute` instead of `--trace ...` to exercise three links.

`--mode failover` is a harness-only opt-in for the sender. It keeps classic
SRT ACK processing. A link is deprioritized after ten NAKs for outstanding
sends since its last confirmation, once at least 100 ms and twice its measured
RTT have elapsed. Only a link's own SRTLA ACK, echoed keepalive or successful
registration confirms it. If all eligible links stall, the original score
still selects a path. While routing, stalled links get an extra keepalive at
most every 100 ms. Pending registrations retry every 500 ms until confirmed
or timed out. These thresholds are experimental. A weak return path can
delay confirmation even with a usable uplink.

The local Moblin receiver checks for expired connections every three seconds
as in the app. A long outage can therefore require a relay restart and group
registration. Results collected before this cleanup was enabled can
underestimate rejoin time.

## Following lost packets across links

The sender experiments build on each other. The app keeps its existing
defaults. The harness modes work with either bonding receiver.

- `--mode retry` adds alternate routing to `failover`. For a retransmission,
  avoid the path that lost the last attempt or still has the packet in
  flight when a responsive alternative scores at least a quarter as high
  as the best responsive link. A bounded cache holds 4096 sequence slots.
  If a slot is reused, the old entry no longer influences selection.
- `--mode repair` also handles lost feedback. With multiple packets in
  flight and no requests queued, retry the oldest outstanding message
  after three RTTs or 160 ms, whichever is longer. After any retry, wait
  at least two RTTs and 80 ms. Stop requesting repairs when at most
  half an RTT remains before the configured latency deadline. Delayed
  acknowledgments can trigger extra traffic. Check `repair_requests` and
  observed retransmissions separately.
- `--mode guarded` adds a limit of two proactive requests per outstanding
  head packet. It suppresses requests when unsent packets are backing up.
  A first attempt to recover a missing loss report can proceed even on a
  path with heavy reordering. Repeat requests are paced and may be suppressed
  by a burst of NAKs or an inflated RTT. Normal SRT loss requests still run.
  `repair_suppressed` counts distinct head packets where at least one request
  was suppressed, including packets repaired later.

The modeled [feedback route](routes/feedback.csv) combines burst loss on
both uplinks with a congested return path that moves from Wi-Fi to 5G.
Use the same footage and receiver while varying one sender behavior.

```sh
./tools/srtla/field.py --video greenwich
field=tools/srtla/.build/field
for route in uplink feedback; do
    for mode in failover retry repair; do
        ./tools/srtla/harness.py --mode "$mode" --trace "tools/srtla/routes/$route.csv" \
            --video "$field/greenwich.webm" --seconds 21 --video-kbps 4500 --packets \
            --receiver belabox-patched --out "tools/srtla/report/$route-$mode"
    done
done
./tools/srtla/harness.py --soak --links 3 --seed 19 --seconds 360 --video "$field/greenwich.webm" \
    --video-kbps 4500 --mode repair --abr adaptive --receiver belabox-patched --out /tmp/repair-19
```

Per-link totals and `timeline.csv` include retries on the same or another
link, dropped retries and delivered NAK packet counts. The previous path
is known only while an attempt is in the 8192-slot history. With `--packets`,
`packets.csv` contains send attempts, relay drop reasons and NAK ranges
that reached the sender. `missing.csv` lists gaps in receiver delivery.
Both use inclusive, zero-based message indices from the SRT handshake.
These logs contain no payload and can grow large during a soak.

`missing_evidence` in the report groups missing messages by what the relay
observed. It first separates messages with no send attempt and those with
at least one attempt accepted into a relay queue. Acceptance does not
guarantee arrival before playout. For the remaining messages it distinguishes
no observed NAK, no retry after a NAK, all attempts on one path and attempts
across multiple paths. A missing NAK may have been lost or never sent.

## Short regression suite

```sh
./tools/srtla/harness.py --check
./tools/srtla/harness.py --only chaos --seconds 24 --seed 19 --check
(cd tools/srtla && ./build.sh live && swift test -c release)
python3 -m unittest discover -s tools/srtla
```

`just test-srtla` accepts the same flags as the script. Use `--list` for names.
The original suite uses two paths, six seconds per scenario and a fixed
500 messages per second with six TS packets plus a null stamp per message.
Reports go to `tools/srtla/report`. Clean uses 10 ms each way, handoff blocks
one link for up to two seconds, loss adds jitter and 2.5% upstream media
loss, and chaos adds alternating blackouts. Loss skips the first and last
half second. The short regression suite checks that faults actually occurred.

## Scope

The package builds the checkout's Swift `SrtSender`, `SrtlaClient`,
`RemoteConnection`, `SrtlaServerClient` and `SrtlaServerClientConnection`.
Each path uses a separate UDP loopback relay. In the default mode a local fixture handles group
registration. When Moblin requests a relay restart the driver removes and
re-adds that endpoint. Stock libsrt receives with a reordering tolerance of
30 packets. Media counters exclude drain traffic, sender statistics include it.
Experimental mode selects SRTLA ACK deduplication. The enhanced SRT sender stays off.

`Support.swift` supplies app settings and utilities and hides physical interfaces.
All paths use the Moblink connection API with equal priorities. The profiles
model transport effects of coverage changes. Real radios, interface discovery,
Moblink tunnel negotiation, the complete app receiver and device playback still
need hardware validation.
