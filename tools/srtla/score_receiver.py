import argparse
import csv
import json
import sys
from pathlib import Path

from receiver_health import analyze
from reconnect import measure
from switcher import delivery_rates, media_guard, switch_timeline


def score(attempt, flags, clear_frames=30):
    first = attempt["first_encoded_frame"]
    span = set(range(first, first + attempt["encoded_frames"]))
    good = {frame for start, stop in attempt["verified_ranges"] for frame in range(start, stop)}
    if len(good) != attempt["verified_frames"] or good - span:
        raise ValueError("Verified ranges do not match the encoded timeline")
    damaged = span - good
    alerts = span.intersection(flags)
    result = dict(total=len(span), damage=len(damaged), detected=len(damaged & alerts),
                  missed=len(damaged - alerts), false_alarms=len(good & alerts))
    if "switcher" not in attempt:
        return result
    start = attempt["first_frame"]
    rates = delivery_rates(attempt["arrival_bytes_per_second"], attempt["switcher"]["seconds"])
    states, _, _ = switch_timeline(rates, 800, 1, 3, 1200)
    live = {start + offset for offset in range(30 * len(states)) if states[offset // 30]}
    guard = media_guard(states, rates, start, span - alerts, clear_frames)
    blocked = False
    hidden = set()
    changes = dict(guard["events"])
    for offset in range(30 * len(states)):
        if offset in changes:
            blocked = changes[offset] == "hide"
        if blocked:
            hidden.add(start + offset)
    result.update(live_damage=len(live - good), hidden_damage=len((live - good) & hidden),
                  hidden_good=len(live & good & hidden), remaining_damage=len(live - good - hidden))
    return result


def compare(folder, controls, waits):
    report = json.loads((folder / "recovery.json").read_text())
    for attempt in report["attempts"]:
        path = folder / attempt["folder"]
        health = analyze(path / "received.ts")
        if "verified_ranges" not in attempt:
            measure(path, report["epoch"], attempt)
        if "verified_ranges" not in attempt:
            raise ValueError(f"{path} has no receiver timeline")
        clean = analyze(path / "encoded.ts") if controls else None
        for mode in ("visible", "impaired"):
            for wait in waits:
                result = score(attempt, health["frames"][mode], wait)
                if clean:
                    result["control_flags"] = len(clean["frames"][mode])
                yield dict(run=str(path), mode=mode, clear_frames=wait, **result)


def main():
    parser = argparse.ArgumentParser(description="Score receiver-only alerts against harness verification")
    parser.add_argument("runs", type=Path, nargs="+")
    parser.add_argument("--controls", action="store_true", help="Also scan each clean encode for false alarms")
    parser.add_argument("--clear-frames", type=int, nargs="+", default=[30],
                        help="Consecutive good frames needed to return live after a decoder alert")
    args = parser.parse_args()
    if min(args.clear_frames) < 1:
        parser.error("--clear-frames must be positive")
    rows = [row for folder in args.runs for row in compare(folder, args.controls, args.clear_frames)]
    writer = csv.DictWriter(sys.stdout, fieldnames=list(dict.fromkeys(k for row in rows for k in row)))
    writer.writeheader()
    writer.writerows(rows)


if __name__ == "__main__":
    main()
