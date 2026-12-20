#!/usr/bin/env python3
import argparse
import csv
import hashlib
import json
import subprocess
from collections import defaultdict
from pathlib import Path

from quality import active_slots, origin, received_slots


def media_bytes(path, start, seconds):
    command = ["ffprobe", "-v", "quiet", "-show_packets", "-show_entries",
               "packet=pts_time,pos", "-of", "csv=p=0", path]
    positions = {0: 0}
    with subprocess.Popen(command, stdout=subprocess.PIPE, text=True) as proc:
        for line in proc.stdout:
            fields = line.strip().split(",")
            if len(fields) >= 2 and fields[1].isdigit() and fields[0] != "N/A":
                second = int(round(30 * (float(fields[0]) - start)) // 30)
                positions[int(fields[1])] = min(max(second, 0), seconds - 1)
        if proc.wait() or len(positions) == 1:
            raise ValueError(f"Cannot reconstruct media rate from {path}")
    buckets = [0] * seconds
    previous = 0
    for pos in sorted(positions):
        buckets[positions[previous]] += pos - previous
        previous = pos
    buckets[positions[previous]] += path.stat().st_size - previous
    return buckets


def sample(folder, basis):
    report = json.loads((folder / "report.json").read_text())
    run, = report["results"]
    if not report["abr"] or "quality" not in run:
        raise ValueError(f"Expected a single live-encode run with quality results in {folder}")
    seconds = report["seconds"]
    path = folder / run["scenario"]
    received = path / "received.ts"
    start = origin(path / "encoded.ts")
    if basis == "arrival":
        if "arrival_bytes_per_second" not in run:
            raise ValueError(f"No arrival log in {folder}. Use --basis media for older runs")
        sizes = run["arrival_bytes_per_second"]
    else:
        sizes = media_bytes(received, start, seconds)
    if sum(sizes) != received.stat().st_size:
        raise ValueError(f"Delivery byte count differs from the saved stream in {folder}")
    with (path / "quality.csv").open() as file:
        scores = list(csv.DictReader(file))
    if len(scores) != seconds * 30:
        raise ValueError(f"Incomplete quality timeline in {folder}")
    video, audio = received_slots(received, start)
    return second_bins(sizes, scores, video, audio)


def second_bins(sizes, scores, video, audio):
    seconds = len(scores) // 30
    active = list(active_slots((float(s["transport_ssim_y"]) for s in scores), video, audio))
    viewer = [float(s["viewer_ssim_y"]) for s in scores]
    bins = []
    for second in range(seconds):
        frames = slice(second * 30, (second + 1) * 30)
        rate = sizes[second] * 8 / 1000 if second < len(sizes) else 0
        bins.append((rate, sum(active[frames]), sum(viewer[frames]) / 30))
    return bins


def switch_timeline(rates, cutoff, cut_seconds, return_seconds, margin):
    live = True
    streak = 0
    last_return = None
    short_returns = 0
    events = []
    states = []
    for second, rate in enumerate(rates, 1):
        states.append(live)
        if second == len(rates):
            break
        qualifying = rate < cutoff if live else rate >= cutoff + margin
        streak = streak + 1 if qualifying else 0
        if streak < (cut_seconds if live else return_seconds):
            continue
        if live:
            if last_return is not None and second - last_return < 10:
                short_returns += 1
        else:
            last_return = second
        live = not live
        events.append((second, "live" if live else "clips", rate))
        streak = 0
    return states, events, short_returns


def simulate(bins, cutoff, cut_seconds, return_seconds, margin):
    rates = [rate for rate, _, _ in bins]
    states, events, short_returns = switch_timeline(rates, cutoff, cut_seconds, return_seconds, margin)
    live_seconds = sum(states)
    good = sum(active for live, (_, active, _) in zip(states, bins) if live)
    live_ssim = sum(ssim for live, (_, _, ssim) in zip(states, bins) if live)
    return dict(cutoff_kbps=cutoff, cut_seconds=cut_seconds, return_seconds=return_seconds,
                margin_kbps=margin, live_s=live_seconds, clips_s=len(bins) - live_seconds,
                active_live_s=round(good / 30, 2), impaired_live_s=round(live_seconds - good / 30, 2),
                live_ssim=round(live_ssim / live_seconds, 6), cuts=sum(e[1] == "clips" for e in events),
                returns=sum(e[1] == "live" for e in events), short_returns=short_returns), events


def delivery_rates(sizes, seconds):
    return [(sizes[i] if i < len(sizes) else 0) * 8 / 1000 for i in range(seconds)]


def media_guard(states, rates, first_frame, verified, clear_frames=30):
    good = bad = displayed = damaged = hidden = high_rate_bad = 0
    blocked = False
    events = []
    for frame in range(30 * len(states)):
        index = frame // 30
        valid = first_frame + frame in verified
        if states[index]:
            if not valid and rates[index] >= 2000:
                high_rate_bad += 1
            if blocked:
                hidden += 1
            elif valid:
                displayed += 1
            else:
                damaged += 1
        good = good + 1 if valid else 0
        bad = bad + 1 if not valid else 0
        if not blocked and bad == 9:
            blocked = True
            events.append((frame + 1, "hide"))
        elif blocked and good == clear_frames:
            blocked = False
            events.append((frame + 1, "clear"))
    return dict(verified_live_frames=displayed, unverified_live_frames=damaged,
                additional_clip_frames=hidden, high_rate_bad_frames=high_rate_bad, events=events)


def recovery_switches(sizes, seconds, first_frame, verified):
    rates = delivery_rates(sizes, seconds)
    good = [sum(frame in verified for frame in range(start, start + 30))
            for start in range(first_frame, first_frame + seconds * 30, 30)]
    results = []
    guard = None
    for cutoff, resume in ((800, 800), (1200, 1200), (1500, 1500), (2000, 2000), (800, 2000)):
        states, events, _ = switch_timeline(rates, cutoff, 1, 3, resume - cutoff)
        if (cutoff, resume) == (800, 2000):
            guard = media_guard(states, rates, first_frame, verified)
        live_frames = sum(count for count, live in zip(good, states) if live)
        results.append(dict(cutoff_kbps=cutoff, return_kbps=resume, below_s=sum(r < cutoff for r in rates),
                            clips_s=seconds - sum(states), verified_live_frames=live_frames,
                            unverified_live_frames=sum(states) * 30 - live_frames, events=events))
    return dict(seconds=seconds, cut_seconds=1, return_seconds=3, policies=results,
                media_guard=guard)


def match_runs(runs, recovery=False, grid=False, latency_sweep=False):
    groups = defaultdict(set)
    settings = {}
    reports = {}
    for folder in runs:
        if recovery:
            report = json.loads((folder / "recovery.json").read_text())
            route = (folder / "trace.csv").read_bytes()
        else:
            report = json.loads((folder / "report.json").read_text())
            run, = report["results"]
            route = (folder / (run["scenario"] + ".csv")).read_bytes()
        seed = report["seed"]
        mode = report["mode"] + ("+refresh" if report.get("refresh_registration") else "")
        for key, label in (("delivery_aware", "delivery-aware"), ("emergency_cut", "emergency-cut"),
                           ("hybrid_pacing", "hybrid-pacing"), ("smooth_deadlines", "smooth-deadlines"),
                           ("capacity_probe", "capacity-probe"), ("fast_release", "fast-release"), ("restore_peak", "restore-peak"),
                           ("adaptive_pacing", "adaptive-pacing"), ("keyframe_pacing", "keyframe-pacing"), ("pace_bursts", "pace-bursts"),
                           ("priority_retries", "priority-retries"), ("gradual_rejoin", "gradual-rejoin"),
                           ("second_chance", "second-chance"), ("adaptive_health", "adaptive-health"),
                           ("media_recovery", "media-recovery"), ("paced_replay", "paced-replay"), ("recovery_keyframes", "recovery-idr"),
                           ("link_replay", "link-replay"), ("hybrid_keyframes", "hybrid-idr"),
                           ("capacity_replay", "capacity-replay"), ("settled_keyframes", "settled-idr"),
                           ("rapid_registration", "rapid-reg"), ("resume_repair", "resume-repair"),
                           ("adaptive_registration", "adaptive-reg"), ("retry_handshake", "retry-handshake"),
                           ("recover_group", "recover-group")):
            if report.get(key):
                mode += "+" + label
        if limit := report.get("encoder_limit"):
            mode += "+encoder-limit-" + "-".join(map(str, limit))
        if report.get("confirmed_retries") is not None:
            mode += "+confirmed-retries" if report["confirmed_retries"] else "+unrestricted-retries"
        if report.get("low_delay_retries"):
            mode += "+low-delay-retries"
        if report.get("early_failover"):
            mode += "+early-failover"
        policy = mode, report["abr"]
        common = report["seconds"], report["receiver"], report["source_sha256"]
        settings_pair = report["video_kbps"], report["latency_ms"]
        if latency_sweep:
            policy += (report["latency_ms"],)
            common += (report["video_kbps"],)
        elif grid:
            policy += settings_pair
        else:
            common += settings_pair
        signature = common, report.get("keyframe_seconds", 1), report.get("rebind"), hashlib.sha256(route).digest()
        if recovery:
            signature += tuple(report.get(k) for k in ("retry_delay", "smart_reconnect", "expire_group",
                                                        "expire_link", "drop_setup", "receiver_library", "belabox_revision"))
        if settings.setdefault(seed, signature) != signature:
            raise ValueError(f"Different source, route or settings for seed {seed} in {folder}")
        if seed in groups[policy]:
            raise ValueError(f"Repeated policy and seed in {folder}")
        groups[policy].add(seed)
        reports[str(folder)] = policy
    if any(seeds != settings.keys() for seeds in groups.values()):
        raise ValueError("Each policy must have the same seeds")
    return reports


def aggregate(rows, policies):
    groups = defaultdict(list)
    for row in rows:
        key = (*policies[row["run"]], row["basis"], row["cutoff_kbps"], row["cut_seconds"],
               row["return_seconds"], row["margin_kbps"])
        groups[key].append(row)
    for key, group in sorted(groups.items()):
        mode, abr, basis, cutoff, cut, duration, margin = key
        totals = {k: round(sum(row[k] for row in group), 2)
                  for k in ("live_s", "clips_s", "active_live_s", "impaired_live_s", "cuts", "returns", "short_returns")}
        seconds = totals["live_s"] + totals["clips_s"]
        score = sum(row["live_ssim"] * row["live_s"] for row in group) / totals["live_s"]
        yield dict(mode=mode, abr=abr, basis=basis, cutoff_kbps=cutoff, cut_seconds=cut,
                   return_seconds=duration, margin_kbps=margin, runs=len(group), seconds=seconds,
                   active_live_pct=round(100 * totals["active_live_s"] / seconds, 2),
                   live_ssim=round(score, 6), **totals)


def main():
    parser = argparse.ArgumentParser(description="Replay a bitrate-triggered switch between live and clips")
    parser.add_argument("runs", type=Path, nargs="+")
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--matched", action="store_true", help="Verify paired runs and pool each policy across seeds")
    parser.add_argument("--basis", choices=["arrival", "media"], default="arrival")
    parser.add_argument("--thresholds", nargs="+", type=int, default=[800, 1000, 1200, 1500, 1800, 2000])
    parser.add_argument("--cut-seconds", type=int, default=1)
    parser.add_argument("--return-seconds", type=int, nargs="+", default=[1, 3])
    parser.add_argument("--margin-kbps", type=int, default=0)
    args = parser.parse_args()
    if min(*args.thresholds, args.cut_seconds, *args.return_seconds) <= 0 or args.margin_kbps < 0:
        parser.error("Use positive thresholds and durations, and a nonnegative return margin")
    policies = match_runs(args.runs) if args.matched else None
    rows = []
    args.out.mkdir(parents=True, exist_ok=True)
    with (args.out / "switches.csv").open("w", newline="") as output, \
            (args.out / "events.csv").open("w", newline="") as transitions, \
            (args.out / "seconds.csv").open("w", newline="") as samples:
        summary = None
        events = csv.writer(transitions)
        events.writerow(["run", "cutoff_kbps", "return_seconds", "second", "state", "kbps"])
        timeline = csv.writer(samples)
        timeline.writerow(["run", "second", "kbps", "active_slots", "viewer_ssim"])
        for folder in args.runs:
            bins = sample(folder, args.basis)
            for i, (rate, active, score) in enumerate(bins):
                timeline.writerow([folder, i, rate, active, round(score, 6)])
            for cutoff in args.thresholds:
                for duration in args.return_seconds:
                    stats, changes = simulate(bins, cutoff, args.cut_seconds, duration, args.margin_kbps)
                    row = dict(run=str(folder), basis=args.basis, **stats)
                    if summary is None:
                        summary = csv.DictWriter(output, fieldnames=row)
                        summary.writeheader()
                    summary.writerow(row)
                    rows.append(row)
                    events.writerows([folder, cutoff, duration, *change] for change in changes)
    if policies:
        pooled = list(aggregate(rows, policies))
        with (args.out / "matched.csv").open("w", newline="") as output:
            writer = csv.DictWriter(output, fieldnames=pooled[0])
            writer.writeheader()
            writer.writerows(pooled)
        print(args.out / "matched.csv")
    print(args.out / "switches.csv")


if __name__ == "__main__":
    main()
