#!/usr/bin/env python3
import argparse
import csv
import json
import statistics
from collections import defaultdict
from pathlib import Path

from switcher import delivery_rates, match_runs


def receiver_stats(attempts):
    rates = []
    for attempt in attempts:
        if "switcher" not in attempt:
            continue
        if "arrival_bytes_per_second" not in attempt:
            return dict(mean_received_kbps=None, peak_received_kbps=None, zero_delivery_s=None)
        rates.extend(delivery_rates(attempt["arrival_bytes_per_second"], attempt["switcher"]["seconds"]))
    return dict(mean_received_kbps=round(sum(rates) / len(rates), 1),
                peak_received_kbps=round(max(rates), 1), zero_delivery_s=rates.count(0))


def guard_stats(switches, cut, resume):
    guards = [s.get("media_guard") for s in switches]
    if (cut, resume) != (800, 2000) or not all(guards):
        guards = []
    return {name: round(sum(g[key] for g in guards) / 30, 3) if guards else None
            for name, key in (("bad_live_above_2mbps_s", "high_rate_bad_frames"),
                              ("guard_extra_clips_s", "additional_clip_frames"),
                              ("guard_verified_live_s", "verified_live_frames"),
                              ("guard_unverified_live_s", "unverified_live_frames"))}


def compare(runs, grid=False, latency_sweep=False):
    groups = defaultdict(list)
    for folder, policy in match_runs(runs, recovery=True, grid=grid, latency_sweep=latency_sweep).items():
        report = json.loads((Path(folder) / "recovery.json").read_text())
        groups[policy].append(report)
    for (mode, abr, *_settings), reports in sorted(groups.items()):
        targets = {r["video_kbps"] for r in reports}
        latencies = {r["latency_ms"] for r in reports}
        attempts = [a for report in reports for a in report["attempts"]]
        switches = [a["switcher"] for a in attempts if "switcher" in a]
        if not switches or any(s["seconds"] <= 0 or not s["policies"] for s in switches):
            raise ValueError(f"No measured switcher time for {mode} {abr}")
        seconds = sum(s["seconds"] for s in switches)
        delivery = receiver_stats(attempts)
        delays = [a["p95_ms"] for a in attempts if "p95_ms" in a]
        mean_p95 = round(statistics.mean(delays), 1) if len(delays) == len(attempts) else None
        by_threshold = defaultdict(list)
        for switch in switches:
            seen = set()
            for policy in switch["policies"]:
                key = (policy["cutoff_kbps"], policy["return_kbps"], switch["cut_seconds"], switch["return_seconds"])
                frames = policy["verified_live_frames"] + policy["unverified_live_frames"]
                if key in seen or frames != (switch["seconds"] - policy["clips_s"]) * 30:
                    raise ValueError(f"Inconsistent switcher coverage for {mode} {abr}")
                seen.add(key)
                by_threshold[key].append(policy)
        for (cut, resume, down, up), rows in sorted(by_threshold.items()):
            verified = sum(row["verified_live_frames"] for row in rows)
            unverified = sum(row["unverified_live_frames"] for row in rows)
            clips = sum(row["clips_s"] for row in rows)
            if len(rows) != len(switches):
                raise ValueError(f"Inconsistent switcher coverage for {mode} {abr}")
            yield dict(mode=mode, abr=abr, cutoff_kbps=cut, return_kbps=resume, cut_seconds=down, return_seconds=up,
                       video_kbps=next(iter(targets)) if len(targets) == 1 else None,
                       latency_ms=next(iter(latencies)) if len(latencies) == 1 else None, **delivery,
                       mean_attempt_p95_ms=mean_p95, **guard_stats(switches, cut, resume),
                       runs=len(reports), recovered=sum(r["recovered"] for r in reports),
                       source_s=sum(r["seconds"] for r in reports),
                       verified_av_s=round(sum(r["verified_s"] for r in reports), 3),
                       attempts=len(attempts), measured_attempts=len(switches), measured_s=seconds,
                       verified_live_pct=round(100 * verified / (30 * seconds), 2),
                       verified_live_s=round(verified / 30, 3), unverified_live_s=round(unverified / 30, 3),
                       clips_s=clips, cuts=sum(e[1] == "clips" for row in rows for e in row["events"]),
                       returns=sum(e[1] == "live" for row in rows for e in row["events"]))


def main():
    parser = argparse.ArgumentParser(description="Pool matched SRTLA recovery trials by switcher setting")
    parser.add_argument("runs", type=Path, nargs="+")
    parser.add_argument("--out", type=Path, required=True)
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--latency-sweep", action="store_true",
                       help="Compare latencies while keeping each seed's video target fixed")
    group.add_argument("--grid", action="store_true",
                        help="Compare bitrate and latency settings as separate policies on matched seeds and traces")
    args = parser.parse_args()
    try:
        rows = list(compare(args.runs, grid=args.grid, latency_sweep=args.latency_sweep))
    except (ValueError, KeyError, OSError) as exc:
        parser.error(str(exc))
    with args.out.open("w", newline="") as stream:
        writer = csv.DictWriter(stream, fieldnames=rows[0])
        writer.writeheader()
        writer.writerows(rows)


if __name__ == "__main__":
    main()
