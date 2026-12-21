import argparse
import csv
import json
import os
import statistics
from collections import Counter
from pathlib import Path

from candidates import FLIGHTS, interaction, plan, validation
from field_cases import GROUP_PROFILES, RTT_PROFILES, SETUP_LOSSES, combined_cases, field_cases, rate_cases, safeguard_cases


def records(folder, attempts, filename):
    for attempt in attempts:
        path = folder / attempt["folder"] / filename
        if path.exists():
            with path.open() as stream:
                yield from csv.DictReader(stream)


def guard_history(folder, attempts):
    applied = 0
    ticks = []
    for attempt in attempts:
        stats = attempt.get("controller_stats", {})
        if "guardApplied" in stats:
            applied += stats["guardApplied"]
            ticks.append(stats["guardRevokedTick"])
        elif attempt["status"] == "disconnected":
            log = folder / attempt["folder"] / "stream.log"
            events = [int(line.split("=")[-1]) for line in log.read_text(errors="replace").splitlines()
                      if line.startswith("Fight guard revoked tick=")]
            applied += bool(events)
            ticks.extend(events)
    return applied, max(ticks, default=0)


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
    combined = event.endswith("-restart")
    conditional = arm == "conditional" or arm.endswith("-conditional")
    if data.get("conditional_pacing", False) != conditional:
        raise ValueError(f"{folder}: wrong conditional pacing policy")
    paced = conditional or arm in ("paced", "drain", "longer", "slower", "extended") or arm.endswith("-paced")
    if data.get("pacing_rate") != (1.2 if arm in ("slower", "extended") else None):
        raise ValueError(f"{folder}: wrong pacing multiplier")
    if data.get("pacing_hold_ms") != {"drain": 100, "longer": 300, "extended": 500}.get(arm) or (
            data.get("deadline_drain", False) != (arm == "drain")):
        raise ValueError(f"{folder}: wrong pacing policy")
    controller = arm.removesuffix("-paced").removesuffix("-conditional")
    expected = dict(abr=controller if suite == "rtt" or controller == "fight" else "fixed",
                    mode="classic" if suite == "handshake" else "retry",
                    adaptive_registration=suite != "handshake",
                    retry_handshake=combined or arm == "retry" or event == "slowstart" or event.endswith("-retry") or
                    event in RTT_PROFILES,
                    recover_group=combined or arm in ("detect", "both"), smart_reconnect=combined or arm in ("probe", "both"),
                    keyframe_pacing=paced, pace_bursts=paced,
                    expire_group=11 if combined else 3.5 if event in ("restart", "partial", *GROUP_PROFILES) else None,
                    expire_link="wifi" if event in ("partial", "split") else None)
    if combined or event in GROUP_PROFILES:
        times = [11] if combined else [3.5, 15.5] if event == "repeat" else [3.5]
        if [e["scheduled"] for e in data["expiry_events"]] != times or any(
                not 0 <= e["fired"] - e["scheduled"] <= 0.25 for e in data["expiry_events"]):
            raise ValueError(f"{folder}: missed receiver change")
        if data.get("swift_reconnect") or "receiver_returns" in data:
            returns = data["receiver_returns"]
            if len(returns) != len(times) or data["recovered"] and any(e["av_s"] is None for e in returns):
                raise ValueError(f"{folder}: incomplete receiver recovery evidence")
    if any(data[key] != value for key, value in expected.items()):
        raise ValueError(f"{folder}: wrong policy or receiver fault")
    encoder = data.get("video_encoder", "x264")
    if encoder == "videotoolbox":
        for attempt in attempts:
            if "first_encoded_frame" in attempt:
                log = (folder / attempt["folder"] / "stream.log").read_text()
                if "Encoder: videotoolbox hardware=1" not in log:
                    raise ValueError(f"{folder}: hardware encoder unverified")
    if data.get("swift_reconnect"):
        for attempt in attempts:
            if attempt["status"] == "disconnected" and attempt.get("path_probe", {}).get("decision") not in (
                    "swift", "trace-ended"):
                raise ValueError(f"{folder}: missing Swift reconnect decision")
    rates = list(records(folder, attempts, "bitrate.csv"))
    setup = list(records(folder, attempts, "setup.csv"))
    injections = {**SETUP_LOSSES, "twice": ["conclusion-reply"] * 2, "both-phases": ["induction-reply", "conclusion-reply"],
                  "slowstart": ["induction"]}.get(event, [event] if event in FLIGHTS else [])
    if combined:
        injections = ["conclusion-reply"]
    if Counter(r["message"] for r in setup if r["drop"] == "injected") != Counter(injections):
        raise ValueError(f"{folder}: wrong setup losses")
    sent = [r for r in setup if r["message"] in ("induction", "conclusion")]
    first = next((a["first_verified_s"] for a in attempts if a.get("first_verified_s") is not None), None)
    policy = [p for a in attempts for p in a.get("switcher", {}).get("policies", [])
              if p["cutoff_kbps"] == 800 and p["return_kbps"] == 2000]
    retries = [a["sender_retransmits"] for a in attempts if "sender_retransmits" in a]
    returns = data.get("receiver_returns", [])
    applied, revoked = guard_history(folder, attempts) if arm.startswith("guarded-fight") else (0, 0)
    if any(a["status"] == "drained" and (
            conditional and "gateOpenings" not in a.get("pacing_stats", {}) or
            arm.startswith("guarded-fight") and "guardApplied" not in a.get("controller_stats", {}))
            for a in attempts):
        raise ValueError(f"{folder}: missing safeguard telemetry")
    probes = [a["path_probe"] for a in attempts if "path_probe" in a]
    return dict(suite=suite, event=event, receiver=receiver, seed=seed, latency=latency, rate=rate, arm=arm,
                source=data["source_sha256"], encoder=encoder, swift=data.get("swift_reconnect", False),
                guard_applied=applied, revoked_tick=revoked,
                receiver_changes=len(data.get("expiry_events", [])),
                verified_returns=sum(e["av_s"] is not None for e in returns) if returns else None,
                slowest_return=max((e["delay_s"] for e in returns if e["delay_s"] is not None), default=None),
                probes=sum(p["probes"] for p in probes),
                encoded_ts_kbps=round(0.24 * sum(int(r["ts_bytes"]) for r in rates) / len(rates)) if rates else None,
                openings=sum(a.get("pacing_stats", {}).get("gateOpenings", 0) for a in attempts),
                closings=sum(a.get("pacing_stats", {}).get("gateClosings", 0) for a in attempts),
                gated=sum(a.get("pacing_stats", {}).get("gatedBursts", 0) for a in attempts),
                drain_releases=sum(a.get("pacing_stats", {}).get("drainReleases", 0) for a in attempts),
                recovered=data["recovered"], attempts=len(attempts),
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
    if batch.get("rate_sweep"):
        expected = rate_cases()
    if batch.get("combined"):
        expected = combined_cases()
    if batch.get("field"):
        expected = field_cases(batch["suite"])
    if batch.get("safeguards"):
        expected = safeguard_cases(batch["suite"], batch.get("combined", False), batch.get("shared_seed"),
                                   batch.get("adaptive_walk", False))
    if batch.get("event"):
        expected = [case for case in expected if case[0] == batch["event"]]
    if not batch["cases"] or Counter(map(tuple, batch["cases"])) != Counter(expected):
        raise ValueError("Incomplete or duplicated trials")
    rows = [score(root, batch["suite"], case) for case in batch["cases"]]
    if any(r["swift"] != (batch.get("swift_reconnect", False) and
                          (batch.get("combined") or r["arm"] in ("probe", "both"))) for r in rows):
        raise ValueError("Unexpected reconnect supervisor")
    if any(r["encoder"] != batch.get("video_encoder", "x264") for r in rows):
        raise ValueError("Unexpected video encoder")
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
