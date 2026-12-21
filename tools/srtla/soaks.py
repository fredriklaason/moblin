#!/usr/bin/env python3
import argparse
import csv
import hashlib
import json
import subprocess
import sys
from pathlib import Path

from harness import ABR_MODES, HERE, MODES
from media_retention import add_media_options, media_session


def results(folder):
    report = json.loads((folder / "report.json").read_text())
    run, = report["results"]
    if not all(key in run for key in ("audio", "bitrate", "quality")):
        raise ValueError(f"Incomplete measurement in {folder}")
    route = hashlib.sha256((folder / "soak.csv").read_bytes()).hexdigest()
    common = {key: report[key] for key in ("seed", "seconds", "latency_ms", "receiver", "video_kbps", "source_sha256")}
    common["route_sha256"] = route
    quality, audio = run["quality"], run["audio"]
    row = dict(mode=report["mode"], abr=report["abr"], passed=run["passed"],
               sent=run["sent"], missing=run["sent"] - run["received"], retries=run["retransmits"],
               repairs=run["repair_requests"], suppressed=run["repair_suppressed"],
               tone_pct=audio["tone_pct"], quiet_ms=audio["quiet_ms"], longest_quiet_ms=audio["longest_quiet_ms"],
               active_av_pct=quality["active_av_pct"], usable_pct=quality["usable_pct"],
               intentional_skips=quality["intentional_skips"], lost_video_slots=quality["lost_video_slots"],
               viewer_ssim=quality["viewer"]["ssim_y"], ts_kbps=run["bitrate"]["ts_kbps"],
               max_encode_lag_ms=run["bitrate"]["max_encode_lag_ms"], folder=str(folder))
    return common, row


def compare_seed(folders):
    expected = None
    for folder in folders:
        common, row = results(folder)
        if expected is not None and common != expected:
            raise ValueError(f"Different source, route or settings in {folder}")
        expected = common
        yield {**common, **row}


def main():
    parser = argparse.ArgumentParser(description="Run matched, continuous SRTLA soaks on several seeds")
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--video", type=Path)
    parser.add_argument("--video-kbps", type=int, default=4500)
    parser.add_argument("--audio-kbps", type=int, default=128)
    parser.add_argument("--seconds", type=int, default=1800)
    parser.add_argument("--links", type=int, choices=[2, 3], default=3)
    parser.add_argument("--latency", type=int, default=1000)
    parser.add_argument("--seeds", nargs="+", type=int, default=[19, 73])
    parser.add_argument("--receiver", default="belabox-patched")
    parser.add_argument("--policies", nargs="+", default=["repair/adaptive", "guarded/survival"])
    add_media_options(parser)
    args = parser.parse_args()
    if len(set(args.seeds)) != len(args.seeds):
        parser.error("Use distinct seeds")
    if len(set(args.policies)) != len(args.policies) or len(args.policies) < 2:
        parser.error("Use at least two distinct policies")
    for policy in args.policies:
        mode, _, abr = policy.partition("/")
        if mode not in MODES or abr not in ABR_MODES:
            parser.error(f"Invalid mode/abr pair {policy}")
    if args.out.exists():
        parser.error("Choose a new output directory to keep the previous experiment intact")
    args.out.mkdir(parents=True)
    reference = None
    with media_session(args), (args.out / "comparison.csv").open("w", newline="") as output:
        writer = None
        for index, seed in enumerate(args.seeds):
            folders = []
            policies = args.policies if index % 2 == 0 else reversed(args.policies)
            for policy in policies:
                mode, abr = policy.split("/")
                folder = args.out / f"{seed}-{mode}-{abr}"
                command = [sys.executable, HERE / "harness.py", "--soak", "--links", str(args.links),
                           "--seed", str(seed), "--seconds", str(args.seconds), "--receiver", args.receiver,
                           "--latency", str(args.latency), "--video-kbps", str(args.video_kbps),
                           "--mode", mode, "--abr", abr, "--out", folder]
                if reference is None:
                    command.extend(["--audio-kbps", str(args.audio_kbps)])
                    if args.video:
                        command.extend(["--video", args.video])
                    reference = folder / "reference.mkv"
                else:
                    command.extend(["--reference", reference])
                if args.keep_media:
                    command.append("--keep-media")
                subprocess.run(command, check=True)
                folders.append(folder)
            rows = list(compare_seed(folders))
            if writer is None:
                writer = csv.DictWriter(output, fieldnames=rows[0])
                writer.writeheader()
            writer.writerows(rows)
            output.flush()
    print(args.out / "comparison.csv")


if __name__ == "__main__":
    main()
