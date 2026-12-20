#!/usr/bin/env python3
import argparse
import csv
import json
from collections import defaultdict
from pathlib import Path

from switcher import match_runs


def compare(runs):
    groups = defaultdict(list)
    for folder, policy in match_runs(runs, recovery=True).items():
        report = json.loads((Path(folder) / "recovery.json").read_text())
        groups[policy].append(report)
    for (mode, abr), reports in sorted(groups.items()):
        attempts = [a for report in reports for a in report["attempts"]]
        switches = [a["switcher"] for a in attempts if "switcher" in a]
        if not switches or any(s["seconds"] <= 0 or not s["policies"] for s in switches):
            raise ValueError(f"No measured switcher time for {mode} {abr}")
        seconds = sum(s["seconds"] for s in switches)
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
    args = parser.parse_args()
    try:
        rows = list(compare(args.runs))
    except (ValueError, KeyError, OSError) as exc:
        parser.error(str(exc))
    with args.out.open("w", newline="") as stream:
        writer = csv.DictWriter(stream, fieldnames=rows[0])
        writer.writeheader()
        writer.writerows(rows)


if __name__ == "__main__":
    main()
