import csv
import json
import math
import statistics
import struct
import subprocess
from pathlib import Path


def origin(path):
    value = subprocess.check_output([
        "ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries", "stream=start_time",
        "-of", "json", path,
    ])
    return float(json.loads(value)["streams"][0]["start_time"])


def reference_args(video):
    if video:
        return ["-stream_loop", "-1", "-i", video.resolve()]
    return ["-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=30"]


def graph(count, start, snapshot=None):
    nodes = []
    for i, name in enumerate("rst"):
        if i == 0:
            timing = "setpts=PTS-STARTPTS,fps=30,scale=-2:720,format=yuv420p"
        else:
            timing = f"scale=-2:720,setsar=1,setpts=PTS-{start}/TB,fps=30:start_time=0:round=near"
        base = f"[{i}:v]{timing},tpad=stop_mode=clone:stop={count},trim=end_frame={count},setpts=N/(30*TB)"
        if snapshot is None:
            nodes.append(base + ",split=4" + "".join(f"[{name}{k}]" for k in range(4)))
        else:
            nodes.append(base + f",select=eq(n\\,{snapshot}),scale=640:-2[{name}]")
    if snapshot is not None:
        nodes.append("[r][s][t]hstack=inputs=3")
    else:
        for label, x, y, a, b in [("encode", "s", "r", 0, 0), ("wire", "t", "s", 0, 2),
                                  ("viewer", "t", "r", 2, 2)]:
            for j, metric in enumerate(("ssim", "psnr")):
                nodes.append(f"[{x}{a+j}][{y}{b+j}]{metric}=stats_file={label}.{metric}")
    return ";".join(nodes)


def values(file, key):
    with file.open() as stream:
        return [float(dict(item.split(":", 1) for item in line.split() if ":" in item)[key])
                for line in stream if line.startswith("n:")]


def compare(folder, seconds, encoded, video, snapshot=True):
    count = seconds * 30
    start = origin(encoded)
    command = ["ffmpeg", "-v", "error", "-y", "-copyts", *reference_args(video),
               "-reinit_filter", "0", "-i", encoded.resolve(),
               "-reinit_filter", "0", "-i", (folder / "received.ts").resolve(), "-filter_complex_threads", "4"]
    with (folder / "quality.log").open("w") as log:
        subprocess.run(command + ["-filter_complex", graph(count, start),
                                   "-an", "-f", "null", "-"], cwd=folder, stderr=log, check=True)
    stats = {}
    series = {}
    for pair in ("encode", "wire", "viewer"):
        ssim = values(folder / f"{pair}.ssim", "Y")
        mse = values(folder / f"{pair}.psnr", "mse_y")
        if len(ssim) != count or len(mse) != count or not all(map(math.isfinite, ssim + mse)):
            raise ValueError(f"{pair}: incomplete quality comparison, see quality.log")
        error = statistics.mean(mse)
        stats[pair] = dict(ssim_y=round(statistics.mean(ssim), 6), min_ssim_y=min(ssim),
                           psnr_y_db=round(10 * math.log10(255 ** 2 / error), 2) if error else None)
        series[pair] = ssim
    worst = min(range(count), key=lambda i: (series["wire"][i], series["viewer"][i]))
    stats["sample_frame"] = worst
    with (folder / "quality.csv").open("w", newline="") as output:
        writer = csv.writer(output)
        writer.writerow(["frame", "encoder_ssim_y", "transport_ssim_y", "viewer_ssim_y"])
        writer.writerows(zip(range(count), *series.values()))
    if snapshot:
        with (folder / "quality.log").open("a") as log:
            subprocess.run(command + ["-filter_complex", graph(count, start, worst), "-frames:v", "1",
                                      "comparison.png"], cwd=folder, stderr=log, check=True)
    return stats, series["wire"]


def timestamps(path):
    command = ["ffprobe", "-threads", "3", "-v", "quiet", "-show_frames", "-show_entries",
               "frame=media_type,best_effort_timestamp_time", "-of", "csv=p=0", path]
    with subprocess.Popen(command, stdout=subprocess.PIPE, text=True) as proc:
        for line in proc.stdout:
            pair = line.strip().split(",")
            if len(pair) >= 2 and pair[0] in ("video", "audio") and pair[1] != "N/A":
                yield pair[0], float(pair[1])
        if proc.wait():
            raise ValueError(f"Cannot read timestamps in {path}")


def received_slots(received, start):
    video = set()
    audio = set()
    for kind, stamp in timestamps(received):
        (video if kind == "video" else audio).add(round((stamp - start) * 30))
    return video, audio


def availability(encoded, received, series):
    start = origin(encoded)
    video, audio = received_slots(received, start)
    expected = {round((stamp - start) * 30) for kind, stamp in timestamps(encoded) if kind == "video"}
    expected.intersection_update(range(len(series)))
    return slot_metrics(series, expected, video, audio)


def active_slots(series, video, audio):
    last_frame = -6
    for i, score in enumerate(series):
        if i in video:
            last_frame = i
        yield i in audio and score >= 0.95 and i - last_frame < 6


def slot_metrics(series, expected, video, audio):
    good = active = 0
    run = longest = 0
    for i, playable in enumerate(active_slots(series, video, audio)):
        active += playable
        if playable and i in video:
            good += 1
            run = 0
        else:
            run += 1
            longest = max(longest, run)
    return dict(usable_pct=round(100 * good / len(series), 2), longest_impaired_ms=round(longest * 1000 / 30),
                impaired_slots=len(series) - good, active_av_pct=round(100 * active / len(series), 2),
                scheduled_video_slots=len(expected), intentional_skips=len(series) - len(expected),
                lost_video_slots=len(expected - video),
                missing_video_slots=len(set(range(len(series))) - video),
                missing_audio_slots=len(set(range(len(series))) - audio))


def audio_windows(pcm, seconds):
    if len(pcm) != seconds * 16000:
        raise ValueError("Incomplete audio measurement")
    quiet = longest = run = 0
    for samples in struct.iter_unpack("<160h", pcm):
        if sum(x * x for x in samples) < 160 * (32768 * 10 ** (-45 / 20)) ** 2:
            quiet += 1
            run += 1
            longest = max(longest, run)
        else:
            run = 0
    return dict(tone_pct=round(100 * (1 - quiet / (50 * seconds)), 3),
                quiet_ms=20 * quiet, longest_quiet_ms=20 * longest)


def measure_tone(encoded, received, seconds):
    start = origin(encoded)
    filters = (f"asetpts=PTS-{start}/TB,aresample=8000:async=1:min_hard_comp=0.01:first_pts=0,"
               f"bandpass=f=997:width_type=h:w=100,apad=whole_len={seconds*8000},atrim=end_sample={seconds*8000}")
    pcm = subprocess.check_output([
        "ffmpeg", "-v", "quiet", "-copyts", "-i", received, "-map", "0:a:0", "-af", filters,
        "-ac", "1", "-f", "s16le", "-",
    ])
    return audio_windows(pcm, seconds)
