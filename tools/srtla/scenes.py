#!/usr/bin/env python3
import argparse
import csv
import json
from collections import defaultdict
from pathlib import Path

from switcher import match_runs, sample

PROFILES = {"defaults": (800, 2500, 0), "example": (450, 1500, 400)}


def classify(kbps, rtt, low, high_rtt, offline):
    if kbps is None or kbps <= offline:
        return "brb"
    if kbps == 1:
        return "previous"
    if kbps <= low or rtt >= high_rtt:
        return "low"
    return "normal"


def replay(bins, rtts, triggers):
    visible = previous = "normal"
    repeats = 0
    for (rate, active, score), rtt in zip(bins, rtts, strict=True):
        observed = classify(rate, rtt, *triggers)
        yield visible, observed, rate, rtt, active, score
        instant = previous == "brb" and observed != "brb"
        repeats = repeats + 1 if observed == previous else 0
        previous = observed
        if instant or repeats == 5:
            if observed != "previous":
                visible = observed
            repeats = 0


def score_run(timeline, clips_on_low):
    scenes = defaultdict(int)
    cuts = returns = short = slots = live = 0
    last_return = None
    ssim = 0
    was_live = True
    for second, (scene, _, _, _, active, quality) in enumerate(timeline):
        scenes[scene] += 1
        on_air = scene == "normal" or (scene == "low" and not clips_on_low)
        if on_air:
            live += 1
            slots += active
            ssim += quality
            if not was_live:
                last_return = second
                returns += 1
        elif was_live:
            cuts += 1
            if last_return is not None and second - last_return < 10:
                short += 1
        was_live = on_air
    return dict(normal_s=scenes["normal"], low_s=scenes["low"], brb_s=scenes["brb"],
                active_live_s=round(slots / 30, 3), impaired_live_s=round(live - slots / 30, 3),
                clips_s=len(timeline) - live, live_ssim=round(ssim / live, 6), cuts=cuts,
                returns=returns, short_returns=short)


def measure(folder):
    report = json.loads((folder / "report.json").read_text())
    run, = report["results"]
    bins = sample(folder, "arrival")
    with (folder / run["scenario"] / "bitrate.csv").open() as file:
        rows = list(csv.DictReader(file))
    if len(rows) != len(bins) * 30:
        raise ValueError(f"Incomplete sender RTT timeline in {folder}")
    return bins, [float(row["rtt_ms"]) for row in rows[29::30]]


def main():
    parser = argparse.ArgumentParser(description="Estimate NOALBS scenes with BELABOX triggers on matched runs")
    parser.add_argument("runs", type=Path, nargs="+")
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    policies = match_runs(args.runs)
    args.out.mkdir(parents=True, exist_ok=True)
    with (args.out / "scenes.csv").open("w", newline="") as events, \
            (args.out / "scores.csv").open("w", newline="") as summary:
        log = csv.writer(events)
        log.writerow(["run", "profile", "second", "scene", "observed", "kbps", "sender_rtt_ms",
                      "active_slots", "viewer_ssim"])
        writer = None
        for folder in args.runs:
            mode, abr = policies[str(folder)]
            bins, rtts = measure(folder)
            for profile, triggers in PROFILES.items():
                timeline = list(replay(bins, rtts, triggers))
                log.writerows([folder, profile, i, *row] for i, row in enumerate(timeline))
                for clips in ("low", "brb"):
                    row = dict(run=str(folder), mode=mode, abr=abr, profile=profile, clips_on=clips,
                               **score_run(timeline, clips == "low"))
                    if writer is None:
                        writer = csv.DictWriter(summary, fieldnames=row)
                        writer.writeheader()
                    writer.writerow(row)
    print(args.out / "scores.csv")


if __name__ == "__main__":
    main()
