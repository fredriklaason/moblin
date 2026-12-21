#!/usr/bin/env python3
import argparse
import csv
import json
import subprocess
import sys
from pathlib import Path

from harness import HERE, MODES, ROUTES
from media_retention import add_media_options, media_session
from review import review


def main():
    parser = argparse.ArgumentParser(description="Compare bitrate policies on one route")
    parser.add_argument("--mode", choices=MODES, default="classic")
    parser.add_argument("--adaptive", action="store_true", help="Include the experimental delay controller")
    parser.add_argument("--survival", action="store_true", help="Include adaptive, early, ladder and survival")
    parser.add_argument("--hybrid", action="store_true", help="Include Roam and both Fight/Roam experiments")
    parser.add_argument("--recovery", action="store_true", help="Include adaptive, recovery and roam")
    parser.add_argument("--out", type=Path, default=HERE / "report" / "compare")
    parser.add_argument("--only", choices=ROUTES, default="crowd")
    parser.add_argument("--trace", type=Path)
    parser.add_argument("--receiver", choices=["stock", "patched", "belabox", "belabox-patched"], default="patched")
    parser.add_argument("--seconds", type=int, default=24)
    parser.add_argument("--video", type=Path)
    parser.add_argument("--video-kbps", type=int, default=3200)
    parser.add_argument("--latency", type=int, default=1000)
    parser.add_argument("--seed", type=int, default=7)
    add_media_options(parser)
    args = parser.parse_args()
    with media_session(args):
        compare_policies(args)


def compare_policies(args):
    args.out.mkdir(exist_ok=True, parents=True)
    route = args.trace or HERE / "routes" / f"{args.only}.csv"
    scenario = "trace" if args.trace else args.only
    trace = route.read_bytes()
    source = None
    results = []
    policies = ["fixed", "fight", "belabox"]
    if args.adaptive or args.survival or args.recovery:
        policies.append("adaptive")
    if args.survival:
        policies.extend(["early", "ladder", "survival"])
    if args.recovery:
        policies.extend(["recovery", "roam"])
    if args.hybrid:
        if "roam" not in policies:
            policies.append("roam")
        policies.extend(["hybrid", "blend"])
    for mode in policies:
        folder = args.out / mode
        command = [sys.executable, HERE / "harness.py", "--abr", mode, "--mode", args.mode, "--out", folder,
                   "--receiver", args.receiver, "--video-kbps", str(args.video_kbps),
                   "--latency", str(args.latency), "--seconds", str(args.seconds), "--seed", str(args.seed)]
        command.extend(["--trace", route] if args.trace else ["--only", args.only])
        if mode != "fixed":
            command.extend(["--reference", args.out / "fixed/reference.mkv"])
        elif args.video:
            command.extend(["--video", args.video])
        if args.keep_media:
            command.append("--keep-media")
        subprocess.run(command, check=True)
        report = json.loads((folder / "report.json").read_text())
        source = source or report["source_sha256"]
        if source != report["source_sha256"] or trace != (folder / f"{scenario}.csv").read_bytes():
            raise SystemExit("Cannot compare runs with different source or route")
        result = report["results"][0]
        if "quality" not in result:
            raise SystemExit(f"Could not compare pictures. See {folder / scenario / 'quality.log'}")
        q = result["quality"]
        results.append(dict(policy=mode, mode=args.mode, passed=result["passed"], ts_kbps=result["bitrate"]["ts_kbps"],
                            sent=result["sent"], missing=result["sent"] - result["received"],
                            encoder_ssim=q["encode"]["ssim_y"], transport_ssim=q["wire"]["ssim_y"],
                            viewer_ssim=q["viewer"]["ssim_y"], usable_pct=q["usable_pct"],
                            audio_gap_ms=result["playback"]["audio"]["max_missing_ms"],
                            tone_pct=result["audio"]["tone_pct"], quiet_ms=result["audio"]["quiet_ms"],
                            intentional_skips=q["intentional_skips"], lost_video_slots=q["lost_video_slots"],
                            video_gap_ms=result["playback"]["video"]["max_missing_ms"]))
    with (args.out / "comparison.csv").open("w", newline="") as output:
        writer = csv.DictWriter(output, fieldnames=results[0])
        writer.writeheader()
        writer.writerows(results)
    review(args.out)
    print((args.out / "comparison.csv").read_text())


if __name__ == "__main__":
    main()
