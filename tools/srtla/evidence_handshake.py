import argparse
import csv
import hashlib
import json
import shutil
import statistics
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
W, H, FPS = 1920, 1080, 30
TILE_W, TILE_H = 912, 513
COLUMNS = (32, 976)
TILE_Y = 160
SECONDS = 24
HOLD = 3.0
PX = TILE_W / SECONDS

BOLD = "/System/Library/Fonts/Supplemental/Arial Bold.ttf"
REGULAR = "/System/Library/Fonts/Supplemental/Arial.ttf"
MONO = "/System/Library/Fonts/SFNSMono.ttf"

SURFACE = "0x191919"
LANE = "0x2a2a2a"
TEXT = "0xefefef"
MUTED = "0x9c9c9c"
ARM_COLOR = {"control": "0xe76624", "retry": "0x338ced"}
GOOD = "0x0aac23"
CRITICAL = "0xeb6263"

CONTROL_REV = "01bb4d448"
CANDIDATE_REV = "26d541373"
ARM_LABEL = {"control": f"BEFORE  {CONTROL_REV}  (base, no handshake retry)",
             "retry": f"AFTER  {CANDIDATE_REV}  (fix/srt-handshake-retries)"}
ARM_SHORT = {"control": "before", "retry": "after"}

SCENES = [
    dict(event="triplet", batch="branch", seed=2021,
         title="Three induction replies lost in a row",
         detail="The receiver's first three answers to the SRT handshake never reach the sender. Short local route."),
    dict(event="slow-start", batch="branch", seed=2021,
         title="First handshake packet lost on a long route",
         detail="One induction request is dropped. Link RTTs about 210-375 ms."),
]

EVENTS = [
    ("triplet", "branch", "3 induction replies lost", 24),
    ("lost-final", "branch", "3 conclusion replies lost", 24),
    ("both-phases", "branch-check", "1 induction + 1 conclusion reply lost", 14),
    ("twice", "branch-check", "2 conclusion replies lost", 14),
    ("slow-start", "branch", "1st induction lost, long route", 24),
    ("slow-final", "branch", "1st conclusion reply lost, long route", 24),
    ("delayed", "branch-check", "No loss, long route", 14),
    ("clean", "branch-clean", "No loss, short route", 14),
]
LOSS_EVENTS = {"triplet", "lost-final", "both-phases", "twice", "slow-start", "slow-final"}
HANDSHAKE = ("induction", "induction-reply", "conclusion", "conclusion-reply")


def run(*command, capture=False):
    result = subprocess.run([str(c) for c in command], check=True, text=True,
                            stdout=subprocess.PIPE if capture else subprocess.DEVNULL,
                            stderr=subprocess.PIPE)
    return result.stdout if capture else None


def sha256(path):
    digest = hashlib.sha256()
    with open(path, "rb") as file:
        for block in iter(lambda: file.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


class Text:

    def __init__(self, folder):
        self.folder = folder
        self.count = 0

    def __call__(self, text, x, y, size, color=TEXT, font=REGULAR, enable=None, box=None):
        self.count += 1
        path = self.folder / f"t{self.count:04d}.txt"
        path.write_text(text)
        options = [f"fontfile='{font}'", f"textfile='{path}'", f"x={x}", f"y={y}",
                   f"fontsize={size}", f"fontcolor={color}"]
        if box:
            options += ["box=1", f"boxcolor={box}", "boxborderw=10"]
        if enable:
            options.append(f"enable='{enable}'")
        return "drawtext=" + ":".join(options)


def box(x, y, w, h, color, enable=None):
    options = f"drawbox=x={x:.1f}:y={y:.1f}:w={max(w, 1):.1f}:h={h:.1f}:color={color}:t=fill"
    return options + (f":enable='{enable}'" if enable else "")


def load_run(folder):
    report = json.loads((folder / "recovery.json").read_text())
    epoch = report["epoch"]
    sessions = []
    for attempt in report["attempts"]:
        path = folder / attempt["folder"]
        with (path / "setup.csv").open() as file:
            setup = list(csv.DictReader(file))
        arrivals = {}
        with (path / "arrivals.csv").open() as file:
            for row in csv.DictReader(file):
                arrivals[int(row["frame"])] = round(int(row["uptime_ns"]) / 1e9 - epoch, 4)
        session = dict(attempt=attempt, folder=path, setup=setup, arrivals=arrivals)
        if arrivals:
            ranges = attempt["verified_ranges"]
            first = next((arrivals[a] for a, b in ranges if b - a >= 30), None)
            if first != attempt["first_verified_s"]:
                raise SystemExit(f"{path}: first verified {first} != scorer {attempt['first_verified_s']}")
            offsets = [t - f / FPS for f, t in arrivals.items()]
            session["latency"] = statistics.median(offsets)
            session["sync_error"] = max(abs(o - session["latency"]) for o in offsets)
            session["spans"] = [(arrivals[a], arrivals[b - 1]) for a, b in ranges]
        sessions.append(session)
    first = next((s["attempt"]["first_verified_s"] for s in sessions
                  if s["attempt"].get("first_verified_s") is not None), None)
    return dict(folder=folder, report=report, sessions=sessions, first=first,
                verified=report["verified_s"], recovered=report["recovered"])


def check_csv(rows, scene_runs):
    for (event, receiver, seed, arm), data in scene_runs.items():
        row, = [r for r in rows if r["event"] == event and r["receiver"] == receiver
                and r["seed"] == str(seed) and r["arm"] == arm]
        expected = float(row["first"]) if row["first"] else None
        if expected != data["first"] or int(row["attempts"]) != len(data["sessions"]):
            raise SystemExit(f"{event} {arm}: results CSV disagrees with recovery.json")


def decoded_frames(session, scratch):
    ts = session["folder"] / "received.ts"
    out = scratch / "frames"
    out.mkdir(parents=True, exist_ok=True)
    times = run("ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries", "frame=pts_time",
                "-of", "csv=p=0", ts, capture=True).split()
    run("ffmpeg", "-v", "error", "-y", "-i", ts, "-map", "0:v:0", "-fps_mode", "passthrough",
        "-vf", f"scale={TILE_W}:{TILE_H}:flags=lanczos", "-q:v", "2", out / "%05d.jpg")
    files = sorted(out.glob("*.jpg"))
    if len(files) != len(times):
        raise SystemExit(f"{ts}: decoded {len(files)} frames, ffprobe lists {len(times)}")
    return {round(float(t.strip(",")) * FPS) - FPS: f for t, f in zip(times, files)}


def tile_sequence(data, scratch, slate):
    shown = []
    for session in data["sessions"]:
        if session["arrivals"]:
            frames = decoded_frames(session, scratch / session["attempt"]["folder"])
            missing = set(session["arrivals"]) - set(frames)
            if missing:
                raise SystemExit(f"{session['folder']}: {len(missing)} arrived frames not decodable")
            end = session["attempt"]["end_s"]
            order = sorted((t, f) for f, t in session["arrivals"].items())
            shown.append((order, frames, end))
    sequence = scratch / "sequence"
    sequence.mkdir(parents=True, exist_ok=True)
    count = int(SECONDS * FPS)
    pictures = 0
    for n in range(count):
        t = n / FPS
        image = slate
        for order, frames, end in shown:
            latest = None
            for arrival, frame in order:
                if arrival > t:
                    break
                latest = frame
            if latest is not None and t <= end:
                image = frames[latest]
        pictures += image != slate
        link = sequence / f"{n:05d}.jpg"
        link.symlink_to(image)
    return sequence, pictures / FPS


def tile_audio(data, scratch):
    parts = []
    for session in data["sessions"]:
        if not session["arrivals"]:
            continue
        ts = session["folder"] / "received.ts"
        start = float(run("ffprobe", "-v", "error", "-select_streams", "a:0", "-show_entries",
                          "stream=start_time", "-of", "csv=p=0", ts, capture=True).split()[0])
        wall = start - 1 + session["latency"]
        end = min(session["attempt"]["end_s"], SECONDS)
        path = scratch / f"{session['attempt']['folder']}.wav"
        run("ffmpeg", "-v", "error", "-y", "-i", ts, "-map", "0:a:0", "-ac", "1", "-ar", "48000",
            "-af", f"afade=t=in:d=0.01,adelay={round(wall * 1000)},apad,atrim=0:{end},"
                   f"afade=t=out:st={end - 0.01}:d=0.01,apad,atrim=0:{SECONDS}", path)
        parts.append(path)
    output = scratch / "audio.wav"
    if not parts:
        run("ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", "anullsrc=r=48000:cl=mono",
            "-t", SECONDS, output)
    elif len(parts) == 1:
        shutil.copy(parts[0], output)
    else:
        inputs = [a for p in parts for a in ("-i", p)]
        run("ffmpeg", "-v", "error", "-y", *inputs, "-filter_complex",
            f"amix=inputs={len(parts)}:normalize=0", output)
    return output


def status_intervals(data):
    items = []
    sessions = data["sessions"]
    for index, session in enumerate(sessions):
        attempt = session["attempt"]
        number = index + 1
        start, end = attempt["start_s"], attempt["end_s"]
        arrive = min(session["arrivals"].values()) if session["arrivals"] else None
        first = attempt.get("first_verified_s")
        if arrive is None:
            items.append((start, end, f"Attempt {number}: handshake not completing"))
        else:
            items.append((start, arrive, f"Attempt {number}: connecting"))
            if first is not None and first > arrive:
                items.append((arrive, first, "Picture arriving"))
            if first is not None:
                items.append((first, SECONDS + HOLD, f"Verified picture and tone since {first:.2f} s"))
        if index + 1 < len(sessions):
            nxt = sessions[index + 1]["attempt"]["start_s"]
            items.append((end, nxt, f"Attempt {number} gave up at {end:.1f} s. Next attempt at {nxt:.1f} s"))
        elif arrive is None:
            items.append((end, SECONDS + HOLD, f"Attempt {number} gave up at {end:.1f} s"))
    items = [(a, SECONDS + HOLD if a < SECONDS <= b else b, t) for a, b, t in items if a < SECONDS]
    return [(max(0, a), min(SECONDS + HOLD, b), t) for a, b, t in items if b > a]


def scene_filters(scene, runs, receiver, text):
    filters = [text(scene["title"], 40, 26, 40, font=BOLD),
               text(scene["detail"], 40, 80, 24, MUTED),
]
    lanes = (("SRT handshake packets: white = sent, grey = reply, red = dropped by the test", 708, 732),
             ("Connection attempts", 770, 794),
             ("Verified picture and tone at the receiver", 832, 856))
    for arm, x0 in zip(("control", "retry"), COLUMNS):
        data = runs[arm]
        filters += [box(x0, 118, 14, 26, ARM_COLOR[arm]),
                    text(ARM_LABEL[arm], x0 + 24, 120, 24, TEXT, BOLD)]
        for label, ly, lane_y in lanes:
            filters += [text(label, x0, ly, 17, MUTED), box(x0, lane_y, TILE_W, 26, LANE)]
        for session in data["sessions"]:
            for row in session["setup"]:
                if row["message"] not in HANDSHAKE:
                    continue
                t = float(row["second"])
                if t >= SECONDS:
                    continue
                x = x0 + t * PX
                if row["drop"]:
                    filters += [box(x - 2, 732, 4, 26, CRITICAL)]
                elif row["direction"] == "up":
                    filters += [box(x - 1, 732, 2, 13, TEXT)]
                else:
                    filters += [box(x - 1, 745, 2, 13, MUTED)]
        for index, session in enumerate(data["sessions"]):
            a = session["attempt"]["start_s"]
            b = min(session["attempt"]["end_s"], SECONDS)
            if a >= SECONDS:
                continue
            filters += [box(x0 + a * PX, 796, (b - a) * PX - 2, 22, ARM_COLOR[arm]),
                        text(str(index + 1), f"{x0 + a * PX + 6:.0f}", 798, 18, TEXT, BOLD)]
            for c, d in session.get("spans", []):
                if c < SECONDS:
                    filters += [box(x0 + c * PX, 858, (min(d, SECONDS) - c) * PX, 22, GOOD)]
        for second in range(0, SECONDS + 1, 2):
            x = x0 + second * PX
            filters += [box(x, 884, 1, 6, MUTED),
                        text(f"{second}", f"{x:.0f}-tw/2", 893, 15, MUTED)]
        filters += [text("seconds since the stream was started", f"{x0 + TILE_W}-tw", 913, 15, MUTED)]
        for a, b, caption in status_intervals(data):
            filters += [text(caption, x0 + 16, TILE_Y + TILE_H - 44, 24, TEXT,
                             enable=f"gte(t,{a:.3f})*lt(t,{b:.3f})", box="0x000000@0.65")]
        if data["first"] is not None:
            result = f"Scored: first verified A/V at {data['first']:.2f} s, {len(data['sessions'])} attempt"
            result += "s" if len(data["sessions"]) > 1 else ""
            when = data["first"]
        else:
            result = f"Scored: no verified A/V in {SECONDS} s, {len(data['sessions'])} attempts"
            when = SECONDS
        filters += [text(result, x0, 944, 26, TEXT, BOLD, enable=f"gte(t,{when:.3f})")]
    receiver_name = "BELABOX srtla_rec with patched SRT" if receiver == "belabox-patched" else "patched SRT"
    filters += [
        text(f"Stored round 19 run, seed {scene['seed']}. Classic SRTLA over three simulated links. Receiver: "
             f"{receiver_name}. 4.5 Mbps x264, 2,000 ms SRT latency.", 40, 988, 18, MUTED),
        text("Unmodified SRT sender file from each commit, built in the test harness (not a full app build). "
             "Sound: the stream's 997 Hz test tone, left ear before, right ear after.", 40, 1014, 18, MUTED),
        text("Footage: \u201cNeo Tokyo \u2013 Kabukicho\u201d by Geisha Tv, CC BY 3.0, Wikimedia Commons, "
             "re-encoded.", 40, 1040, 18, MUTED),
    ]
    return filters


def render_scene(scene, runs, receiver, scratch, out):
    text = Text(scratch / "text")
    text.folder.mkdir(parents=True, exist_ok=True)
    clock = (f"drawtext=fontfile='{MONO}':text='t = %{{eif\\:min(t\\,{SECONDS})\\:d}}."
             f"%{{eif\\:mod(floor(min(t\\,{SECONDS})*10)\\,10)\\:d}} s':x=w-tw-40:y=34:fontsize=34:"
             f"fontcolor={TEXT}")
    static = ",".join(scene_filters(scene, runs, receiver, text))
    graph = [
        f"color=c={SURFACE}:s={W}x{H}:r={FPS}:d={SECONDS + HOLD}[bg]",
        f"[0:v]tpad=stop_mode=clone:stop_duration={HOLD},setpts=PTS-STARTPTS[a]",
        f"[1:v]tpad=stop_mode=clone:stop_duration={HOLD},setpts=PTS-STARTPTS[b]",
        f"[bg][a]overlay={COLUMNS[0]}:{TILE_Y}[ba]",
        f"[ba][b]overlay={COLUMNS[1]}:{TILE_Y}:shortest=1,{static},{clock}[base]",
        f"color=c=white:s=2x156:r={FPS}:d={SECONDS + HOLD}[ph]",
        "[ph]split[ph0][ph1]",
    ]
    graph.append(f"[base][ph0]overlay=x='{COLUMNS[0]}+min(t,{SECONDS})*{PX:.5f}-1':y=728:eval=frame[p0]")
    graph.append(f"[p0][ph1]overlay=x='{COLUMNS[1]}+min(t,{SECONDS})*{PX:.5f}-1':y=728:eval=frame,"
                 "format=yuv420p[v]")
    graph.append(f"[2:a][3:a]amerge=inputs=2,volume=-6dB,apad=whole_dur={SECONDS + HOLD}[aout]")
    script = scratch / "graph.txt"
    script.write_text(";\n".join(graph))
    run("ffmpeg", "-v", "error", "-y",
        "-framerate", FPS, "-i", runs["control"]["sequence"] / "%05d.jpg",
        "-framerate", FPS, "-i", runs["retry"]["sequence"] / "%05d.jpg",
        "-i", runs["control"]["audio"], "-i", runs["retry"]["audio"],
        "-/filter_complex", script, "-map", "[v]", "-map", "[aout]", "-t", SECONDS + HOLD,
        *encoding(), out)


def encoding():
    return ["-c:v", "libx264", "-preset", "slow", "-crf", "18", "-pix_fmt", "yuv420p", "-r", FPS,
            "-profile:v", "high", "-c:a", "aac", "-b:a", "160k", "-ar", "48000", "-ac", "2"]


def summarize(rows):
    def mean(values):
        return sum(values) / len(values) if values else None
    loss = [r for r in rows if r["event"] in LOSS_EVENTS]
    healthy = [r for r in rows if r["event"] not in LOSS_EVENTS]
    stats = {}
    for arm in ("control", "retry"):
        mine = [r for r in loss if r["arm"] == arm]
        stats[arm] = dict(
            loss_runs=len(mine),
            first_attempt=sum(r["attempts"] == "1" for r in mine),
            never=sum(not r["first"] for r in mine),
            healthy_ok=sum(r["recovered"] == "True" for r in healthy if r["arm"] == arm),
            healthy_runs=sum(r["arm"] == arm for r in healthy))
        for event in ("triplet", "lost-final", "slow-start", "slow-final", "delayed", "clean"):
            values = [float(r["first"]) for r in rows if r["event"] == event and r["arm"] == arm and r["first"]]
            stats[arm][event] = dict(n=sum(r["event"] == event and r["arm"] == arm for r in rows),
                                     delivered=len(values), mean=mean(values))
        long_loss = [float(r["first"]) for r in rows if r["event"] in ("slow-start", "slow-final")
                     and r["arm"] == arm and r["first"]]
        triple = [float(r["first"]) for r in rows if r["event"] in ("triplet", "lost-final")
                  and r["arm"] == arm and r["first"]]
        stats[arm]["long_single"] = dict(delivered=len(long_loss), mean=mean(long_loss),
                                         n=stats[arm]["slow-start"]["n"] + stats[arm]["slow-final"]["n"])
        stats[arm]["triple"] = dict(delivered=len(triple), mean=mean(triple),
                                    n=stats[arm]["triplet"]["n"] + stats[arm]["lost-final"]["n"])
    return stats


def card(path, filters, duration=None):
    if duration is None:
        graph = f"color=c={SURFACE}:s={W}x{H}:d=1," + ",".join(filters)
        run("ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", graph, "-frames:v", "1", "-update", "1", path)
    else:
        run("ffmpeg", "-v", "error", "-y", "-loop", "1", "-framerate", FPS, "-i", path,
            "-f", "lavfi", "-i", "anullsrc=r=48000:cl=stereo", "-t", duration, *encoding(),
            path.with_suffix(".mp4"))


def title_filters(stats, text):
    c, r = stats["control"], stats["retry"]
    lines = [
        (f"Lost handshake packet tests: connected on the first attempt in {r['first_attempt']}/{r['loss_runs']} "
         f"runs after, {c['first_attempt']}/{c['loss_runs']} before"),
        (f"One packet lost on a long route: first verified A/V at {r['long_single']['mean']:.2f} s after, "
         f"{c['long_single']['mean']:.2f} s before (mean of {r['long_single']['delivered']} runs each)"),
        (f"Three replies lost in a row: verified A/V at {r['triple']['mean']:.2f} s after in "
         f"{r['triple']['delivered']}/{r['triple']['n']} runs, none within 24 s before in "
         f"{c['triple']['n'] - c['triple']['delivered']}/{c['triple']['n']}"),
        (f"No loss: {r['healthy_ok']}/{r['healthy_runs']} after and {c['healthy_ok']}/{c['healthy_runs']} before. "
         f"Mean {r['clean']['mean']:.2f} vs {c['clean']['mean']:.2f} s short route, "
         f"{r['delayed']['mean']:.2f} vs {c['delayed']['mean']:.2f} s long route"),
    ]
    filters = [text("fix/srt-handshake-retries", 120, 170, 64, font=BOLD),
               text(f"\u201cRetry unanswered SRT handshake packets\u201d  {CANDIDATE_REV}  vs. base  {CONTROL_REV}",
                    120, 260, 32, MUTED)]
    for index, line in enumerate(lines):
        filters += [box(120, 384 + index * 84, 8, 40, ARM_COLOR["retry"]),
                    text(line, 150, 390 + index * 84, 30)]
    filters += [text("36 stored local replays on one Mac from round 19. Simulated Wi-Fi and cellular links, "
                     "no phone or real carrier.", 120, 790, 24, MUTED),
                text("Following: two of these runs side by side, in real time.", 120, 830, 24, MUTED)]
    return filters


def summary_filters(rows, text):
    left, right, top, row_h = 560, 1580, 200, 92
    scale = (right - left) / 24
    filters = [text("All 36 stored runs: when verified picture and tone first reached the receiver", 60, 40, 38,
                    font=BOLD),
               text("Each filled square is one run (BELABOX and patched-SRT receivers), labelled with the mean. "
                    "Hollow squares right of the trace-end line: no verified A/V.", 60, 96, 22, MUTED)]
    for arm, x in (("control", 60), ("retry", 620)):
        filters += [box(x, 148, 18, 18, ARM_COLOR[arm]),
                    text(ARM_LABEL[arm], x + 28, 147, 20, TEXT, BOLD)]
    for index, (event, batch, label, seconds) in enumerate(EVENTS):
        y = top + index * row_h
        filters += [text(label, 60, y + 18, 24, TEXT), box(left, y + 46, right - left, 1, LANE),
                    box(left + seconds * scale, y + 6, 2, row_h - 14, MUTED)]
        for lane, arm in enumerate(("control", "retry")):
            cy = y + 26 + lane * 34
            mine = [r for r in rows if r["event"] == event and r["arm"] == arm]
            for k, r in enumerate(sorted(mine, key=lambda r: (r["receiver"], r["seed"]))):
                jitter = (k - (len(mine) - 1) / 2) * 3
                if r["first"]:
                    x = left + float(r["first"]) * scale
                    filters += [box(x - 7, cy - 7 + jitter, 14, 14, ARM_COLOR[arm])]
                else:
                    x = left + seconds * scale + 14 + k * 18
                    filters += [f"drawbox=x={x:.0f}:y={cy - 7}:w=14:h=14:color={ARM_COLOR[arm]}:t=3"]
            values = [float(r["first"]) for r in mine if r["first"]]
            if values:
                avg = sum(values) / len(values)
                note = f"mean {avg:.2f} s" + ("" if len(values) == len(mine) else f" ({len(values)}/{len(mine)})")
                filters += [text(note, f"{left + avg * scale + 16:.0f}", cy - 10, 18, MUTED)]
            else:
                filters += [text(f"none in {seconds} s ({len(mine)} runs)",
                                 f"{left + seconds * scale + 14 + len(mine) * 18 + 8:.0f}", cy - 10, 18, MUTED)]
    axis = top + len(EVENTS) * row_h + 8
    for second in range(0, 25, 2):
        x = left + second * scale
        filters += [box(x, axis, 1, 8, MUTED), text(str(second), f"{x:.0f}-tw/2", axis + 14, 18, MUTED)]
    filters += [text("seconds from stream start to first frame of a 30-frame verified run", left, axis + 44, 20,
                     MUTED),
                text("Classic SRTLA, 4.5 Mbps x264, 2,000 ms SRT latency. Before: 01bb4d448. After: 26d541373. "
                     "Source: report/round19/branch-results.csv.", 60, 1040, 18, MUTED)]
    return filters


def verify(path, expected):
    probe = json.loads(run("ffprobe", "-v", "error", "-show_entries",
                           "format=duration:stream=codec_name,codec_type,width,height,r_frame_rate,"
                           "pix_fmt,channels,sample_rate", "-of", "json", path, capture=True))
    run("ffmpeg", "-v", "error", "-xerror", "-i", path, "-f", "null", "-")
    duration = float(probe["format"]["duration"])
    if abs(duration - expected) > 0.1:
        raise SystemExit(f"{path}: duration {duration} != {expected}")
    return probe


def channel_activity(path, start, length):
    err = subprocess.run(["ffmpeg", "-v", "info", "-ss", str(start), "-t", str(length), "-i", str(path),
                          "-map", "0:a", "-af", "astats=measure_overall=none:measure_perchannel=RMS_level",
                          "-f", "null", "-"], text=True, check=True, capture_output=True).stderr
    levels = [line.split(":")[-1].strip() for line in err.splitlines() if "RMS level dB" in line]
    if len(levels) != 2:
        raise ValueError(f"{path}: expected two channels at {start} s")
    return [None if value == "-inf" else float(value) for value in levels]


def main():
    parser = argparse.ArgumentParser(description="Reconstruct handshake comparisons from stored round 19 trials")
    parser.add_argument("--runs", type=Path, default=HERE / "report/round19")
    parser.add_argument("--receiver", default="belabox-patched", choices=("belabox-patched", "patched"))
    parser.add_argument("--out", type=Path, default=HERE / "report/round20/evidence")
    parser.add_argument("--keep", action="store_true", help="keep intermediate frames")
    args = parser.parse_args()
    for font in (BOLD, REGULAR, MONO):
        if not Path(font).exists():
            raise SystemExit(f"missing font {font}")
    results = args.runs / "branch-results.csv"
    with results.open() as file:
        rows = list(csv.DictReader(file))
    if len(rows) != 36:
        raise SystemExit(f"{results}: expected 36 trials, found {len(rows)}")
    args.out.mkdir(parents=True, exist_ok=True)
    scratch = Path(tempfile.mkdtemp(prefix="frames-", dir=args.out.resolve()))
    try:
        return render(args, results, rows, scratch)
    finally:
        if not args.keep:
            shutil.rmtree(scratch)


def render(args, results, rows, scratch):
    manifest = dict(runs=str(args.runs), receiver=args.receiver, results_csv=sha256(results), scenes=[],
                    control=CONTROL_REV, candidate=CANDIDATE_REV)

    slate = scratch / "slate.jpg"
    text = Text(scratch / "slate-text")
    text.folder.mkdir()
    run("ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i",
        f"color=c=0x0d0d0d:s={TILE_W}x{TILE_H}:d=1," + ",".join([
            text("NO PICTURE", "(w-tw)/2", "(h-th)/2-30", 64, "0x5a5a5a", BOLD),
            text("nothing has reached the receiver", "(w-tw)/2", "(h-th)/2+30", 26, "0x5a5a5a")]),
        "-frames:v", "1", "-update", "1", "-q:v", "2", slate)

    segments = []
    stats = summarize(rows)
    text = Text(scratch / "card-text")
    text.folder.mkdir()
    title = scratch / "title.png"
    card(title, title_filters(stats, text))
    card(title, None, duration=6)
    segments.append((title.with_suffix(".mp4"), 6.0))

    for number, scene in enumerate(SCENES, 1):
        runs = {}
        for arm in ("control", "retry"):
            folder = args.runs / scene["batch"] / f"{scene['event']}-{args.receiver}-{scene['seed']}-2000-4500-{arm}"
            data = load_run(folder)
            work = scratch / f"scene{number}-{arm}"
            data["sequence"], data["picture_s"] = tile_sequence(data, work, slate)
            data["audio"] = tile_audio(data, work)
            runs[arm] = data
        check_csv(rows, {(scene["event"], args.receiver, scene["seed"], arm): runs[arm] for arm in runs})
        out = scratch / f"scene{number}.mp4"
        (scratch / f"scene{number}").mkdir()
        render_scene(scene, runs, args.receiver, scratch / f"scene{number}", out)
        segments.append((out, SECONDS + HOLD))
        manifest["scenes"].append(dict(
            event=scene["event"], title=scene["title"],
            runs={arm: dict(folder=str(d["folder"]), attempts=len(d["sessions"]), first_verified_s=d["first"],
                            verified_s=d["verified"], recovered=d["recovered"],
                            picture_on_screen_s=round(d["picture_s"], 3),
                            receive_latency_s=[round(s["latency"], 4) for s in d["sessions"] if "latency" in s],
                            max_frame_sync_error_s=[round(s["sync_error"], 4) for s in d["sessions"]
                                                    if "sync_error" in s],
                            received_ts_sha256=[sha256(s["folder"] / "received.ts") for s in d["sessions"]
                                                if s["arrivals"]])
                  for arm, d in runs.items()}))

    text = Text(scratch / "summary-text")
    text.folder.mkdir()
    summary = args.out / "handshake-summary.png"
    card(summary, summary_filters(rows, text))
    card(summary, None, duration=7)
    shutil.move(summary.with_suffix(".mp4"), scratch / "summary.mp4")
    segments.append((scratch / "summary.mp4", 7.0))

    final = args.out / "handshake-retries.mp4"
    listing = scratch / "concat.txt"
    listing.write_text("".join(f"file '{p}'\n" for p, _ in segments))
    run("ffmpeg", "-v", "error", "-y", "-f", "concat", "-safe", "0", "-i", listing, "-c", "copy",
        "-movflags", "+faststart", final)
    total = sum(d for _, d in segments)
    probe = verify(final, total)

    upload = args.out / "handshake-retries-720p.mp4"
    run("ffmpeg", "-v", "error", "-y", "-i", final, "-vf", "scale=1280:720:flags=lanczos", "-c:v", "libx264",
        "-preset", "slow", "-crf", "24", "-pix_fmt", "yuv420p", "-c:a", "aac", "-b:a", "96k",
        "-movflags", "+faststart", upload)
    verify(upload, total)
    if upload.stat().st_size >= 10_000_000:
        raise SystemExit(f"{upload}: {upload.stat().st_size} bytes, too large for a PR attachment")
    still = args.out / "handshake-still.png"
    moment = 6.0 + 8.0
    run("ffmpeg", "-v", "error", "-y", "-ss", moment, "-i", final, "-frames:v", "1", "-update", "1", still)

    checks = {}
    for name, start in (("scene1_t8", 6.0 + 8.0), ("scene2_t8", 6.0 + SECONDS + HOLD + 8.0),
                        ("scene2_t20", 6.0 + SECONDS + HOLD + 20.0)):
        left, right = channel_activity(final, start, 1)
        if right is None or right < -45 or (name == "scene2_t20") != (left is not None and left >= -45):
            raise ValueError(f"{final}: unexpected audio activity at {start} s")
        checks[name] = dict(left_control_rms_db=left, right_retry_rms_db=right)
    manifest.update(output=str(final), output_sha256=sha256(final), upload=str(upload), upload_sha256=sha256(upload),
                    upload_bytes=upload.stat().st_size, duration_s=float(probe["format"]["duration"]),
                    streams=probe["streams"], audio_checks=checks, summary_stats=stats,
                    still=str(still), summary_png=str(summary), segments=[[str(p), d] for p, d in segments])
    (args.out / "manifest.json").write_text(json.dumps(manifest, indent=2, allow_nan=False) + "\n")
    print(json.dumps(dict(output=str(final), duration_s=manifest["duration_s"], audio_checks=checks), indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
