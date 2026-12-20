import argparse
import csv
import json
import os
import statistics
from collections import Counter
from pathlib import Path

from candidates import FLIGHTS, interaction, plan, validation


def records(folder, attempts, filename):
    for attempt in attempts:
        path = folder / attempt["folder"] / filename
        if path.exists():
            with path.open() as stream:
                yield from csv.DictReader(stream)


def score(root, suite, case):
    event, receiver, seed, latency, rate, arm = case
    folder = root / "-".join(map(str, case))
    data = json.loads((folder / "recovery.json").read_text())
    attempts = data["attempts"]
    if (receiver, seed, latency, rate) != tuple(data[k] for k in ("receiver", "seed", "latency_ms", "video_kbps")):
        raise ValueError(f"{folder}: mismatched parameters")
    if data["pending_drops"] or (data["expire_group"] is not None and data["expired_at"] is None):
        raise ValueError(f"{folder}: missed fault")
    if not attempts or any("analysis_error" in a or a["status"] == "error" for a in attempts):
        raise ValueError(f"{folder}: transport or analysis error")
    expected = dict(abr=arm if suite == "rtt" else "fixed",
                    mode="classic" if suite == "handshake" else "retry",
                    adaptive_registration=suite != "handshake",
                    retry_handshake=arm == "retry" or event == "slowstart" or event.endswith("-retry"),
                    recover_group=arm in ("detect", "both"), smart_reconnect=arm in ("probe", "both"),
                    keyframe_pacing=arm == "paced", pace_bursts=arm == "paced",
                    expire_group=3.5 if event in ("restart", "partial") else None,
                    expire_link="wifi" if event == "partial" else None)
    if any(data[key] != value for key, value in expected.items()):
        raise ValueError(f"{folder}: wrong policy or receiver fault")
    rates = list(records(folder, attempts, "bitrate.csv"))
    setup = list(records(folder, attempts, "setup.csv"))
    injections = {"twice": ["conclusion-reply"] * 2, "both-phases": ["induction-reply", "conclusion-reply"],
                  "slowstart": ["induction"]}.get(event, [event] if event in FLIGHTS else [])
    if Counter(r["message"] for r in setup if r["drop"] == "injected") != Counter(injections):
        raise ValueError(f"{folder}: wrong setup losses")
    sent = [r for r in setup if r["message"] in ("induction", "conclusion")]
    first = next((a["first_verified_s"] for a in attempts if a.get("first_verified_s") is not None), None)
    policy = [p for a in attempts for p in a.get("switcher", {}).get("policies", [])
              if p["cutoff_kbps"] == 800 and p["return_kbps"] == 2000]
    retries = [a["sender_retransmits"] for a in attempts if "sender_retransmits" in a]
    return dict(suite=suite, event=event, receiver=receiver, seed=seed, latency=latency, rate=rate, arm=arm,
                source=data["source_sha256"], recovered=data["recovered"], attempts=len(attempts),
                handshakes=len(sent), first=first, verified=data["verified_s"], gap=data["longest_unverified_s"],
                post_start=data.get("post_start_unverified_s"), late=max((int(r["late_ms"]) for r in rates), default=None),
                target=round(statistics.mean(int(r["target_kbps"]) for r in rates)) if rates else None,
                overflow=sum(int(r["overflow"]) for r in records(folder, attempts, "timeline.csv")),
                mismatch=sum(a.get("video_mismatch_frames", 0) for a in attempts),
                tone_missing=sum(a.get("missing_tone_frames", 0) for a in attempts),
                retries=sum(retries) if len(retries) == len(attempts) else None,
                age=max((a.get("pacing_stats", {}).get("maxDelayMs", 0) for a in attempts), default=None),
                clips=sum(p["clips_s"] for p in policy) if policy else None,
                live=sum(p["verified_live_frames"] for p in policy) if policy else None,
                damaged=sum(p["unverified_live_frames"] for p in policy) if policy else None,
                observed=sum(a.get("switcher", {}).get("seconds", 0) for a in attempts) if policy else None)


def collect(root):
    batch = json.loads((root / "plan.json").read_text())
    design = validation if batch.get("validation") else plan
    expected = interaction() if batch.get("interaction") else design(batch["suite"])
    if Counter(map(tuple, batch["cases"])) != Counter(expected):
        raise ValueError("Incomplete or duplicated trials")
    rows = [score(root, batch["suite"], case) for case in batch["cases"]]
    if len({r["source"] for r in rows}) != 1:
        raise ValueError("Source footage changed within the batch")
    with (root / "trials.csv").open("w", newline="") as file:
        writer = csv.DictWriter(file, fieldnames=rows[0].keys())
        writer.writeheader()
        writer.writerows(rows)
    return rows


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("roots", type=Path, nargs="+")
    parser.add_argument("--combined", type=Path)
    args = parser.parse_args()
    combined = []
    for folder in args.roots:
        rows = collect(folder)
        print(folder, len(rows), "trials,", sum(row["recovered"] for row in rows), "passed")
        if args.combined:
            batch = os.path.relpath(folder, args.combined.parent)
            combined.extend(dict(batch=batch, **row) for row in rows)
    if combined:
        with args.combined.open("w", newline="") as file:
            writer = csv.DictWriter(file, fieldnames=combined[0].keys())
            writer.writeheader()
            writer.writerows(combined)
