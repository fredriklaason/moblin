import argparse
import bisect
import math
import json
import operator
import re
import subprocess
import sys
import tempfile
from array import array
from pathlib import Path

WIDTH, HEIGHT = 64, 36
WINDOW = 0.01
CORRUPT = re.compile(r"Packet corrupt \(stream = (\d+), dts = (-?\d+)\)")
VIDEO = re.compile(r"\[Parsed_showinfo_\d+ @ [^\]]+\] \[info\] n:\s*\d+ pts:\s*-?\d+ pts_time:(\S+).*?iskey:(\d)")
AUDIO = re.compile(r"\[Parsed_ashowinfo_\d+ @ [^\]]+\] \[info\] n:\s*\d+ pts:\s*-?\d+ pts_time:(\S+).*?rate:(\d+) nb_samples:(\d+)")


def probe(path, ffprobe="ffprobe"):
    output = subprocess.check_output([ffprobe, "-v", "error", "-show_entries",
                                      "stream=index,codec_type,codec_name,time_base", "-of", "json", path])
    streams = {}
    for stream in json.loads(output)["streams"]:
        kind = stream.get("codec_type")
        if kind in ("video", "audio") and kind not in streams:
            num, den = stream["time_base"].split("/")
            streams[kind] = dict(index=stream["index"], codec=stream["codec_name"], time_base=int(num) / int(den))
    return streams


def decode(path, ffmpeg="ffmpeg", ffprobe="ffprobe"):
    streams = probe(path, ffprobe)
    result = dict(video=[], pixels=b"", audio=[], pcm=array("h"), corrupt=dict(video=[], audio=[]),
                  errors=dict(video=[], audio=[]))
    if not streams:
        return result
    with tempfile.TemporaryDirectory() as folder:
        graph, outputs = [], []
        if "video" in streams:
            graph.append(f"[0:v:0]showinfo,scale={WIDTH}:{HEIGHT}:flags=area,format=gray[v]")
            outputs += ["-map", "[v]", "-fps_mode", "passthrough", "-f", "rawvideo", f"{folder}/v.raw"]
        if "audio" in streams:
            graph.append("[0:a:0]aformat=sample_fmts=s16:channel_layouts=mono,ashowinfo[a]")
            outputs += ["-map", "[a]", "-f", "s16le", f"{folder}/a.raw"]
        command = [ffmpeg, "-hide_banner", "-nostdin", "-nostats", "-loglevel", "level+info", "-threads", "1",
                   "-filter_complex_threads", "1", "-copyts", "-i", str(path), "-filter_complex", ";".join(graph), *outputs, "-y"]
        process = subprocess.run(command, stderr=subprocess.PIPE, stdout=subprocess.DEVNULL, text=True,
                                 errors="replace", check=False)
        if process.returncode:
            raise RuntimeError(process.stderr[-2000:])
        kinds = {stream["index"]: kind for kind, stream in streams.items()}
        decoders = {f"[{stream['codec']} @": kind for kind, stream in streams.items()}
        seen = set()
        for line in process.stderr.splitlines():
            if match := VIDEO.search(line):
                result["video"].append((float(match[1]), match[2] == "1"))
            elif match := AUDIO.search(line):
                result["audio"].append((float(match[1]), int(match[3]), int(match[2])))
            elif match := CORRUPT.search(line):
                kind = kinds.get(int(match[1]))
                if kind and match.groups() not in seen:
                    seen.add(match.groups())
                    result["corrupt"][kind].append(int(match[2]) * streams[kind]["time_base"])
            else:
                for prefix, kind in decoders.items():
                    if line.startswith(prefix) and ("[error]" in line or "concealing" in line):
                        result["errors"][kind].append(len(result[kind]))
        if "video" in streams:
            result["pixels"] = Path(folder, "v.raw").read_bytes()
        if "audio" in streams:
            result["pcm"] = array("h", Path(folder, "a.raw").read_bytes())
            if sys.byteorder == "big":
                result["pcm"].byteswap()
    if len(result["pixels"]) != len(result["video"]) * WIDTH * HEIGHT or len(result["pcm"]) != sum(
            samples for _, samples, _ in result["audio"]):
        raise ValueError(f"{path}: decoded samples do not match FFmpeg timestamps")
    return result


def differences(pixels, size=WIDTH * HEIGHT):
    frames = [pixels[i:i + size] for i in range(0, len(pixels) - size + 1, size)]
    return [None] + [sum(map(abs, map(operator.sub, a, b))) / size for a, b in zip(frames, frames[1:])]


def median(values):
    values = sorted(values)
    return values[len(values) // 2] if values else 0.0


def slot(time, fps, origin):
    return round((time - origin) * fps)


def video_findings(frames, diffs, corrupt=(), errors=(), fps=30, origin=1.0, expected=None,
                   still=0.05, motion=1.5, context=5, longest=90, run=4):
    order, indices = [], []
    for position, (time, _) in enumerate(frames):
        index = slot(time, fps, origin)
        if index not in indices[-1:]:
            order.append(position)
            indices.append(index)
    present = sorted(set(indices))
    if not present:
        return dict(decoded=0, first=None, last=None, missing=list(range(expected or 0)), repeated=[], corrupt=[],
                    tainted=[])
    first, last = present[0], present[-1]
    span = range(0 if expected else first, max(expected or 0, last + 1))
    missing = set(span) - set(present)
    keys = {index for position, index in zip(order, indices) if frames[position][1]}
    damaged = set()
    times = sorted((frames[position][0], index) for position, index in zip(order, indices))
    for dts in corrupt:
        position = bisect.bisect_left(times, (dts - 0.5 / fps,))
        if position < len(times):
            damaged.add(times[position][1])
    for ordinal in errors:
        if frames:
            damaged.add(slot(frames[min(ordinal, len(frames) - 1)][0], fps, origin))
    damaged &= set(present)
    tainted = set()
    affected = False
    for index in present:
        if index in keys:
            affected = False
        elif index > first and index - 1 in missing:
            affected = True
        if index in damaged:
            affected = True
        if affected:
            tainted.add(index)
    faults = damaged | missing
    scores = [diffs[position] if position < len(diffs) else None for position in order]
    repeated = set()
    k = 0
    while k < len(order):
        if scores[k] is None or scores[k] > still:
            k += 1
            continue
        end = k
        while end + 1 < len(order) and scores[end + 1] is not None and scores[end + 1] <= still:
            end += 1
        before = [s for s in scores[max(0, k - context):k] if s is not None and s > still]
        after = [s for s in scores[end + 1:end + 1 + context] if s is not None and s > still]
        near = any(index + d in faults for index in indices[k:end + 1] for d in range(-2, 3))
        if (end - k + 1 >= run or near) and end - k + 1 <= longest and median(before) >= motion and median(after) >= motion:
            repeated.update(indices[k:end + 1])
        k = end + 1
    return dict(decoded=len(frames), first=first, last=last, missing=sorted(missing), repeated=sorted(repeated),
                corrupt=sorted(damaged), tainted=sorted(tainted))


def audio_findings(frames, pcm, corrupt=(), errors=(), silent=8, loud=200, shortest=0.02, context=3):
    events = []
    spans = [(time, samples / rate) for time, samples, rate in frames]
    for (time, duration), (following, _) in zip(spans, spans[1:]):
        if following - (time + duration) > min(0.005, duration / 2):
            events.append(dict(kind="gap", start=round(time + duration, 4), end=round(following, 4)))
    typical = median([duration for _, duration in spans]) or 1024 / 48000
    for dts in corrupt:
        events.append(dict(kind="corrupt", start=round(dts, 4), end=round(dts + typical, 4)))
    for ordinal in errors:
        if spans:
            time, duration = spans[min(ordinal, len(spans) - 1)]
            events.append(dict(kind="error", start=round(time, 4), end=round(time + duration, 4)))
    windows = []
    offset = 0
    for time, samples, rate in frames:
        step = max(1, round(WINDOW * rate))
        for begin in range(0, samples - step + 1, step):
            chunk = pcm[offset + begin:offset + begin + step]
            if not chunk:
                break
            peak = max(max(chunk), -min(chunk))
            energy = (sum(x * x for x in chunk[::4]) / len(chunk[::4])) ** 0.5
            windows.append((time + begin / rate, step / rate, peak, energy))
        offset += samples
    k = 0
    while k < len(windows):
        if windows[k][2] > silent:
            k += 1
            continue
        end = k
        while end + 1 < len(windows) and windows[end + 1][2] <= silent and \
                abs(windows[end + 1][0] - windows[end][0] - windows[end][1]) < 0.002:
            end += 1
        start_time, finish = windows[k][0], windows[end][0] + windows[end][1]
        before = windows[max(0, k - context):k]
        after = windows[end + 1:end + 1 + context]
        if finish - start_time >= shortest - 1e-6 and len(before) == context and len(after) == context and \
                min(w[3] for w in before + after) >= loud:
            events.append(dict(kind="dropout", start=round(start_time, 4), end=round(finish, 4)))
        k = end + 1
    events.sort(key=lambda event: (event["start"], event["kind"]))
    return events


def covered(events, fps=30, origin=1.0, minimum=0.001):
    slots = set()
    for event in events:
        for index in range(int((event["start"] - origin) * fps) - 1, int((event["end"] - origin) * fps) + 2):
            low, high = origin + index / fps, origin + (index + 1) / fps
            if min(high, event["end"]) - max(low, event["start"]) >= minimum:
                slots.add(index)
    return sorted(slots)


def intervals(indices):
    spans = []
    for index in sorted(set(indices)):
        if spans and index == spans[-1][1] + 1:
            spans[-1][1] = index
        else:
            spans.append([index, index])
    return spans


def analyze(path, fps=30, origin=1.0, expected=None, ffmpeg="ffmpeg", ffprobe="ffprobe"):
    if fps <= 0 or not math.isfinite(origin) or (expected is not None and expected <= 0):
        raise ValueError("Expected a positive frame rate and frame count and a finite timestamp origin")
    decoded = decode(path, ffmpeg, ffprobe)
    video = video_findings(decoded["video"], differences(decoded["pixels"]), decoded["corrupt"]["video"],
                           decoded["errors"]["video"], fps, origin, expected)
    events = audio_findings(decoded["audio"], decoded["pcm"], decoded["corrupt"]["audio"], decoded["errors"]["audio"])
    if not decoded["audio"] and video["first"] is not None:
        events.append(dict(kind="absent", start=origin + video["first"] / fps, end=origin + (video["last"] + 1) / fps))
    if not decoded["video"] and decoded["audio"] and expected is None:
        start = slot(decoded["audio"][0][0], fps, origin)
        end = slot(decoded["audio"][-1][0], fps, origin)
        video["missing"] = list(range(start, end + 1))
    audio = covered(events, fps, origin)
    sets = dict(missing=video["missing"], repeated=video["repeated"], corrupt=video["corrupt"],
                tainted=video["tainted"], audio=audio)
    visible = sorted(set().union(*(sets[key] for key in ("missing", "repeated", "corrupt", "audio"))))
    impaired = sorted(set(visible) | set(video["tainted"]))
    sets.update(visible=visible, impaired=impaired)
    return dict(fps=fps, origin=origin, decoded=dict(video=video["decoded"], audio=len(decoded["audio"])),
                first=video["first"], last=video["last"], frames=sets,
                intervals={key: intervals(value) for key, value in sets.items()}, audio_events=events)


def main():
    parser = argparse.ArgumentParser(description="Reference-free receiver health from a received transport stream")
    parser.add_argument("paths", nargs="+", type=Path)
    parser.add_argument("--fps", type=int, default=30)
    parser.add_argument("--origin", type=float, default=1.0)
    parser.add_argument("--frames", type=int, help="Expected frame count, to count leading and trailing loss")
    parser.add_argument("--summary", action="store_true")
    args = parser.parse_args()
    for path in args.paths:
        report = analyze(path, args.fps, args.origin, args.frames)
        if args.summary:
            report = dict(path=str(path), first=report["first"], last=report["last"],
                          counts={key: len(value) for key, value in report["frames"].items()},
                          intervals=report["intervals"]["visible"])
        else:
            report["path"] = str(path)
        print(json.dumps(report))


if __name__ == "__main__":
    main()
