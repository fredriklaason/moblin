# Moblin SRTLA harness

Run from the repository root on macOS with Xcode, Python 3.9+, FFmpeg with libx264,
ffprobe, pkg-config and libsrt. Homebrew supplies the media and build tools with
`brew install ffmpeg pkgconf srt x264`. The first build fetches Swift Collections.
No account, signing, camera, phone or public stream is needed.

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
adds the experimental delay controller. `--mode` selects the same sender
policy for each run. The comparison verifies the
lossless source hash and identical route bytes, then writes
`report/compare/comparison.csv` with a pass flag for each policy. A failed
quality check remains a valid comparison. Open `report/compare/index.html` to
switch controllers and slide between the source and either decoded stage at
the same source timestamp. The chosen moment is the lowest transport
SSIM across the selected policies. Use the full-run metrics for averages.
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

## Long runs

```sh
./tools/srtla/harness.py --soak --links 3 --seconds 7200 --seed 19 --receiver belabox-patched --abr belabox --out /tmp/walk-19
./tools/srtla/harness.py --trace /tmp/walk-19/soak.csv --seconds 7200 --abr fight --out /tmp/replay-19
```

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
python3 -m unittest discover -s tools/srtla
(cd tools/srtla && ./build.sh && swift test -c release)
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
