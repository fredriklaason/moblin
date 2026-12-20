import argparse
import csv
import json
import math
import sys
from pathlib import Path

from live_health import score_live
from reconnect import unrepaired_packets


def window_stats(attempt, start, end):
    runs = [(max(a, start), min(b, end)) for a, b in attempt["verified_ranges"] if a < end and b > start]
    keys = [k for k in attempt["keyframes"] if start <= k < end]
    matched = set(keys).intersection(attempt["verified_video_keyframes"])
    best = max((b - a for a, b in runs), default=0)
    return dict(verified_frames=sum(b - a for a, b in runs), longest_run=best, sustained=int(best >= 30),
                first_sustained_frame=next((a for a, b in runs if b - a >= 30), None),
                keyframes=len(keys), matched_keys=len(matched),
                usable_keys=sum(k + 30 <= end for k in matched))


def controller_stats(rows, epoch, start_s, end_s):
    result = dict(controller_ticks=0, limited_ticks=0, adaptive_ticks=0)
    counters = {"delivery_cuts": "first_delivery_cut_s", "emergency_cuts": "first_emergency_cut_s",
                "fast_steps": "first_fast_step_s", "restore_steps": "first_restore_step_s",
                "probe_steps": "first_probe_step_s", "probe_backoffs": "first_probe_backoff_s",
                "smooth_releases": "first_smooth_release_s", "deadline_releases": "first_deadline_release_s"}
    previous = dict.fromkeys(counters, 0)
    result.update(previous)
    result.update(dict.fromkeys(counters.values()))
    pacing = []
    budgets = []
    samples = []
    for row in rows:
        t = int(row["uptime_ns"]) / 1e9 - epoch
        if t >= end_s:
            break
        for key, first in counters.items():
            current = int(row.get(key) or 0)
            if t >= start_s and current > previous[key]:
                result[key] += current - previous[key]
                if result[first] is None:
                    result[first] = round(t, 4)
            previous[key] = current
        if t >= start_s:
            result["controller_ticks"] += 1
            result["limited_ticks"] += int(row["applied_bps"]) < int(row["requested_bps"])
            if row.get("pacing_kbps"):
                result["adaptive_ticks"] += int(row.get("adaptive_active", 1))
                pacing.append(int(row["pacing_kbps"]))
                budgets.append(int(row["hold_budget_ms"]))
            if row["delivered_bps"]:
                samples.append(int(row["delivered_bps"]))
    return dict(result, mean_pacing_kbps=round(sum(pacing) / len(pacing)) if pacing else None,
                min_hold_budget_ms=min(budgets, default=None), delivery_samples=len(samples),
                acknowledged_kbps=round(sum(samples) / len(samples) / 1000) if samples else None)


def verified_rate_frame(attempt, rows, threshold):
    targets = {int(row["frame"]): int(row["target_kbps"]) for row in rows}
    start, stop = min(targets), max(targets) + 1
    for first, last in attempt["verified_ranges"]:
        count = 0
        for frame in range(max(first, start), min(last, stop)):
            count = count + 1 if targets[frame] >= threshold else 0
            if count == 30:
                return frame - 29
    return None


def analyze(folder, start_s, end_s):
    report = json.loads((folder / "recovery.json").read_text())
    start, end = (math.ceil(round(t * 30, 6)) for t in (start_s, end_s))
    if not 0 <= start < end <= report["seconds"] * 30:
        raise ValueError(f"{folder} has no such time window")
    if len(report["attempts"]) != 1:
        raise ValueError(f"{folder} needs a single uninterrupted session")
    attempt, = report["attempts"]
    if "verified_ranges" not in attempt or attempt["status"] != "drained":
        raise ValueError(f"{folder} has no complete verification")
    path = folder / attempt["folder"]
    with (path / "bitrate.csv").open() as source:
        rows = [r for r in csv.DictReader(source) if start <= int(r["frame"]) < end]
    if len(rows) != end - start:
        raise ValueError(f"{folder} has incomplete encoder coverage")
    result = dict(run=folder.name, seed=report["seed"], latency_ms=report["latency_ms"],
                  start_frame=start, stop_frame=end, initial_kbps=int(rows[0]["target_kbps"]),
                  encoded_kbps=round(0.24 * sum(int(r["ts_bytes"]) for r in rows) / len(rows)),
                  **window_stats(attempt, start, end))
    if report.get("video_kbps"):
        result["first_verified_half_target_frame"] = verified_rate_frame(attempt, rows, report["video_kbps"] / 2)
        result["mean_target_kbps"] = round(sum(int(row["target_kbps"]) for row in rows) / len(rows))
    if any(report.get(flag) for flag in ("delivery_log", "delivery_aware", "emergency_cut", "adaptive_pacing")):
        with (path / "controller.csv").open() as source:
            result.update(controller_stats(csv.DictReader(source), report["epoch"], start_s, end_s))
    lost = unrepaired_packets(path, start_s, end_s)
    if lost is not None:
        result.update(unrepaired=len(lost), overflow=sum(p["drop"] == "overflow" for p in lost),
                      never_retried=sum(not p["retries"] for p in lost))
    if report.get("live_health"):
        health = score_live(path, attempt)
        result.update({f"session_{key}": value for key, value in health.items()})
    return result


def main():
    parser = argparse.ArgumentParser(description="Measure the same source-time window across reconnect runs")
    parser.add_argument("runs", type=Path, nargs="+")
    parser.add_argument("--start", type=float, required=True)
    parser.add_argument("--end", type=float, required=True)
    args = parser.parse_args()
    try:
        results = [analyze(folder, args.start, args.end) for folder in args.runs]
    except (OSError, ValueError, KeyError) as exc:
        parser.error(str(exc))
    writer = csv.DictWriter(sys.stdout, fieldnames=list(dict.fromkeys(k for row in results for k in row)))
    writer.writeheader()
    writer.writerows(results)


if __name__ == "__main__":
    main()
