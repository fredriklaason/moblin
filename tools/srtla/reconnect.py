import csv
import json
import math
import subprocess
import time
from collections import Counter

from hotspot import replay as replay_hotspot
from live_health import score_live
from switcher import recovery_switches


class Disconnect(RuntimeError):
    pass


def blackouts(profiles):
    changes = {}
    for link, samples in profiles.items():
        for row in samples:
            changes.setdefault(row.second, {})[link] = bool(row.up_mbps)
    links = {}
    start = None
    windows = []
    for t, update in sorted(changes.items()):
        links.update(update)
        if not any(links.values()):
            if start is None:
                start = t
        elif start is not None:
            windows.append((start, t))
            start = None
    if start is not None:
        windows.append((start, None))
    return windows


def recover(args, profiles, report, lines, transport):
    attempts = []
    delay = 5 if args.retry_delay is None else args.retry_delay
    report.pop("results", None)
    args.pending_drops = list(report.get("drop_setup", []))
    args.expiry_events = []
    args.epoch = time.monotonic()
    report.update(retry_delay=delay, attempts=attempts, epoch=args.epoch)
    while time.monotonic() - args.epoch < args.seconds:
        folder = args.out / f"attempt-{len(attempts) + 1}"
        args.attempt_start = time.monotonic() - args.epoch if attempts else 0
        event = dict(folder=folder.name, start_s=round(args.attempt_start, 3))
        attempts.append(event)
        try:
            result = transport(args, "trace", profiles, None, folder)
            event.update(status="drained", sent=result["sent"], received=result["received"])
            for key in ("pacing_stats", "controller_stats", "rejoin_stats", "keyframe_retries", "second_chance_sent",
                        "keyframe_stats", "paced_replay_stats", "arrival_bytes_per_second", "sender_retransmits", "repair_requests",
                        "sender_drops", "max_gap_ms", "p95_ms"):
                if key in result:
                    event[key] = result[key]
        except Disconnect as exc:
            event.update(status="disconnected", reason=str(exc))
            if hasattr(exc, "path"):
                event.update(path_probe=exc.path, disconnected_s=round(exc.at, 4))
        except (OSError, ValueError, RuntimeError, subprocess.TimeoutExpired) as exc:
            event.update(status="error", reason=str(exc))
        event["end_s"] = round(time.monotonic() - args.epoch, 3)
        if args.rebind and (folder / "rebind.json").exists():
            event["rebind"] = json.loads((folder / "rebind.json").read_text())["events"]
        print(event["folder"], event["status"], event["end_s"], event.get("reason", ""), flush=True)
        pause = 0 if "path_probe" in event else delay
        if event["status"] != "disconnected" or event["end_s"] + pause >= args.seconds:
            break
        time.sleep(pause)
    report.update(pending_drops=args.pending_drops, expiry_events=args.expiry_events,
                  expired_at=args.expiry_events[0]["fired"] if args.expiry_events else None)
    finish(args, profiles, report, lines)
    return int(not report["recovered"])


def media(path, options):
    return subprocess.check_output([
        "ffmpeg", "-v", "quiet", "-copyts", "-threads", "2", "-i", path, *options, "-"
    ], text=True).splitlines()


def pictures(path):
    frames = {}
    for line in media(path, ["-map", "0:v:0", "-fps_mode", "passthrough", "-enc_time_base", "1:30",
                             "-c:v", "rawvideo", "-threads:v", "1", "-f", "framecrc"]):
        if line.startswith("0,"):
            _, _, tick, _, _, checksum = line.split(",", 5)
            frames[int(tick) - 30] = checksum.strip()
    return frames


def audible(path):
    filters = ("bandpass=f=997:width_type=h:w=100,"
               "astats=metadata=1:reset=1:measure_perchannel=none:measure_overall=RMS_level,"
               "ametadata=mode=print:key=lavfi.astats.Overall.RMS_level:file=-")
    frames = set()
    for line in media(path, ["-map", "0:a:0", "-af", filters, "-f", "null"]):
        if line.startswith("frame:"):
            frame = round(float(line.split("pts_time:")[1]) * 30) - 30
        elif line.startswith("lavfi.astats.Overall.RMS_level=") and float(line.split("=")[1]) >= -45:
            frames.add(frame)
    return frames


def measure(folder, epoch, event):
    arrivals = {}
    log = folder / "arrivals.csv"
    if log.exists():
        with log.open() as file:
            for row in csv.DictReader(file):
                arrivals[int(row["frame"])] = round(int(row["uptime_ns"]) / 1e9 - epoch, 4)
    rates = folder / "bitrate.csv"
    if rates.exists():
        with rates.open() as file:
            rows = list(csv.DictReader(file))
        if rows:
            if "keyframe" in rows[0]:
                event["keyframes"] = [int(row["frame"]) for row in rows if row["keyframe"] == "1"]
                event["keyframe_requests"] = [int(row["frame"]) for row in rows if row["keyframe_requested"] == "1"]
            event.update(first_encoded_frame=int(rows[0]["frame"]), encoded_frames=len(rows),
                         encoded_ts_kbps=round(0.24 * sum(int(row["ts_bytes"]) for row in rows) / len(rows), 1))
    if not arrivals:
        return {}
    event.update(first_frame=min(arrivals), first_delivery_s=min(arrivals.values()),
                 last_delivery_s=max(arrivals.values()))
    sent = pictures(folder / "encoded.ts")
    received = pictures(folder / "received.ts")
    audio = audible(folder / "received.ts")
    if "keyframes" in event:
        event["verified_video_keyframes"] = [i for i in event["keyframes"] if i in sent and received.get(i) == sent[i]]
    good = {i: t for i, t in arrivals.items() if i in audio and i in sent and sent[i] == received.get(i)}
    event.update(verified_frames=len(good), arrived_frames=len(arrivals),
                 video_mismatch_frames=sum(i in sent and received.get(i) != sent[i] for i in arrivals),
                 missing_tone_frames=sum(i not in audio for i in arrivals))
    event["verified_ranges"] = [[a, b + 1] for a, b in verified_runs(good, 0, float("inf"))]
    event["first_verified_s"] = sustained(good, 0, float("inf"))
    return good


def verified_runs(frames, up, until):
    first = last = None
    for frame, arrival in sorted(frames.items()):
        if frame / 30 < up or frame / 30 >= until:
            continue
        if last is None or frame != last + 1 or arrival - frames[last] > 0.2:
            if last is not None:
                yield first, last
            first = frame
        last = frame
    if last is not None:
        yield first, last


def sustained(frames, up, until):
    return next((frames[a] for a, b in verified_runs(frames, up, until) if b - a + 1 >= 30), None)


def receiver_returns(events, sessions, seconds):
    returns = []
    for index, event in enumerate(events):
        start = event["fired"]
        end = events[index + 1]["fired"] if index + 1 < len(events) else seconds
        back = next((t for frames in sessions if (t := sustained(frames, start, end)) is not None), None)
        returns.append(dict(start_s=start, av_s=back, delay_s=round(back - start, 3) if back is not None else None))
    return returns


def verified_timeline(sessions, seconds):
    ticks = sorted({i for frames in sessions for i in frames if 0 <= i < seconds * 30})
    stops = [-1, *ticks, seconds * 30]
    longest = max(end - start - 1 for start, end in zip(stops, stops[1:]))
    return dict(verified_s=round(len(ticks) / 30, 3), longest_unverified_s=round(longest / 30, 3))


def rebind_diagnosis(sessions, start, end, seconds):
    first = math.ceil(round(start * 30, 6))
    stop = math.ceil(round(end * 30, 6))
    found = [(b - a + 1, a, b, frames) for frames in sessions for a, b in verified_runs(frames, start, end)]
    useful = min(((frames[f], f) for frames in sessions for f in frames if first <= f < stop), default=(None, None))
    later = next((t for frames in sessions if (t := sustained(frames, start, seconds)) is not None), None)
    result = dict(window_s=round(end - start, 3), window_frames=stop - first, latest_start_frame=stop - 30,
                  first_useful_s=useful[0], first_useful_frame=useful[1], unbounded_av_s=later)
    if not found:
        return dict(result, best_run=None, cause="no verified frames")
    length, a, b, frames = max(found, key=lambda run: (run[0], -run[1]))
    result["best_run"] = dict(first_frame=a, last_frame=b, frames=length, first_s=frames[a])
    if length >= 30:
        return dict(result, cause=None)
    return dict(result, cause="window ended" if b == stop - 1 else "run broken")


def rebind_windows(attempts, sessions, seconds):
    groups = []
    for number, attempt in enumerate(attempts, 1):
        for event in attempt.get("rebind", []):
            t = event["second"]
            if not groups or t - groups[-1]["last_s"] >= 1:
                groups.append(dict(start_s=t, links=[]))
            group = groups[-1]
            group["last_s"] = t
            group["links"].append(event["link"])
            group["folder"] = attempt.get("folder", f"attempt-{number}")
    for i, group in enumerate(groups):
        start = group["last_s"]
        end = groups[i + 1]["start_s"] if i + 1 < len(groups) else seconds
        back = next((t for frames in sessions if (t := sustained(frames, start, end)) is not None), None)
        group.update(av_s=back, delay_s=round(back - start, 3) if back is not None else None,
                     diagnosis=rebind_diagnosis(sessions, start, end, seconds))
    return groups


def unrepaired_packets(folder, up, until):
    if not (folder / "missing.csv").exists() or not (folder / "packets.csv").exists():
        return None
    missing = set()
    with (folder / "missing.csv").open() as file:
        for row in csv.DictReader(file):
            missing.update(range(int(row["first"]), int(row["last"]) + 1))
    if not missing:
        return []
    history = {}
    with (folder / "packets.csv").open() as file:
        for row in csv.DictReader(file):
            if row["event"] not in ("send", "retry"):
                continue
            for seq in range(int(row["first"]), int(row["last"]) + 1):
                if seq in missing:
                    history.setdefault(seq, []).append((float(row["second"]), row["link"], row["event"], row["drop"]))
    paths = []
    if (folder / "rebind.json").exists():
        paths = json.loads((folder / "rebind.json").read_text()).get("paths", [])
    packets = []
    for seq, events in sorted(history.items()):
        sends = [e for e in events if e[2] == "send"]
        if not sends or not up <= sends[0][0] < until:
            continue
        retries = []
        for t, link, kind, drop in events:
            if kind != "retry":
                continue
            path = next((p for p in paths if p["link"] == link and (p["opened_s"] or 0) <= t
                         and (p["retired_s"] is None or t < p["retired_s"])), None)
            retries.append(dict(
                s=t, link=link, drop=drop or None,
                unrecognized=bool(path and (path["recognized_s"] is None or t < path["recognized_s"])),
                before_change_s=round(path["retired_s"] - t, 3) if path and path["retired_s"] is not None else None))
        packets.append(dict(seq=seq, sent_s=sends[0][0], link=sends[0][1], drop=sends[0][3] or None, retries=retries))
    return packets


def describe_unrepaired(packets):
    drops = Counter(f"{p['link']} {p['drop'] or 'forwarded'}" for p in packets)
    last = [p["retries"][-1] for p in packets if p["retries"]]
    near_change = sum(r["unrecognized"] or (r["before_change_s"] is not None and r["before_change_s"] <= 0.5) for r in last)
    return (f"{len(packets)} unrepaired packets first sent {min(p['sent_s'] for p in packets)}–"
            f"{max(p['sent_s'] for p in packets)} s ({', '.join(f'{k} {v}' for k, v in sorted(drops.items()))}). "
            f"{len(packets) - len(last)} never retransmitted, {near_change} last retransmitted onto a path that was "
            "unrecognized or changed address within 0.5 s.")


def media_interruptions(sessions, first, seconds):
    end = seconds * 30
    gaps = []
    cursor = first
    for frames in sessions:
        for frame in sorted(frames):
            if frame < cursor or frame >= end:
                continue
            if frame > cursor:
                gaps.append([cursor, frame])
            cursor = frame + 1
    if cursor < end:
        gaps.append([cursor, end])
    episodes = []
    for start, stop in gaps:
        if not episodes or start - episodes[-1]["end_frame"] >= 30:
            episodes.append(dict(start_frame=start, missing_frames=0))
        episode = episodes[-1]
        episode["end_frame"] = stop
        episode["missing_frames"] += stop - start
        episode["span_s"] = round((stop - episode["start_frame"]) / 30, 3)
    return episodes


def finish(args, profiles, report, lines):
    sessions = []
    attempts = report["attempts"]
    for event in attempts:
        try:
            folder = args.out / event["folder"]
            if report.get("hotspot_probes") and (folder / "hops.csv").exists():
                replay_hotspot(folder, profiles, args.seed, event["start_s"], min(args.seconds, event["end_s"]))
            sessions.append(measure(folder, args.epoch, event))
        except (ValueError, OSError, subprocess.CalledProcessError) as exc:
            event["analysis_error"] = str(exc)
            sessions.append({})
        status = event.get("reason", event["status"])
        lines.append(f"- {event['folder']} from {event['start_s']} to {event['end_s']} s — {status}")
        if "arrival_bytes_per_second" in event and "first_frame" in event and "analysis_error" not in event:
            seconds = (args.seconds * 30 - event["first_frame"]) // 30
            if seconds > 0:
                switches = recovery_switches(event["arrival_bytes_per_second"], seconds, event["first_frame"], sessions[-1])
                event["switcher"] = switches
                clips = switches["policies"][-1]["clips_s"]
                lines.append(f"  - Simulated clips for {clips} of {seconds} complete seconds after first delivery "
                             "(cut below 800 kbps for 1 s, return at 2000 kbps for 3 s).")
                guard = switches["media_guard"]
                lines.append(f"  - {guard['high_rate_bad_frames'] / 30:.2f} s of damaged live A/V in bins at or above "
                             f"2000 kbps. A simulated decoder guard would add {guard['additional_clip_frames'] / 30:.2f} s "
                             f"of clips and leave {guard['unverified_live_frames'] / 30:.2f} s of damaged live A/V.")
        if report.get("live_health") and "verified_ranges" in event:
            health = score_live(folder, event)
            event["live_health"] = health
            lines.append(f"  - Live receiver flagged {health['detected']} of {health['damage']} damaged slots "
                         f"by playout, with {health['false_alarms']} false alarms and {health['waiting']} startup slots.")
        if report.get("keyframe_pacing") and (pacing := event.get("pacing_stats")):
            lines.append(f"  - Paced {pacing['keyframes']} keyframe bursts and {pacing.get('otherBursts', 0)} other bursts, "
                         f"held {pacing['heldPackets']} packets, "
                         f"maximum packet age {pacing['maxDelayMs']} ms, {pacing['deadlineReleases']} deadline releases.")
        if report.get("delivery_aware") or report.get("emergency_cut"):
            actions = event.get("controller_stats", {})
            lines.append(f"  - Delivery cuts {actions.get('deliveryCuts', 0)}, emergency cuts {actions.get('cuts', 0)}, "
                         f"emergency-limited ticks {actions.get('limitedTicks', 0)}.")
        if report.get("fast_release") and (actions := event.get("controller_stats")):
            lines.append(f"  - Fast cap steps {actions['fastSteps']}, bitrate restoration steps {actions['restoreSteps']}.")
        if report.get("adaptive_pacing") and (pacing := event.get("pacing_stats")):
            lines.append(f"  - Adaptive pacing ticks {pacing['adaptiveTicks']}, final rate {pacing['rateKbps']} kbps.")
        if report.get("hybrid_pacing") and (actions := event.get("controller_stats")):
            lines.append(f"  - Hybrid pacing entered {actions['hybridEntries']} times for {actions['hybridTicks']} ticks.")
        if report.get("smooth_deadlines") and (pacing := event.get("pacing_stats")):
            lines.append(f"  - Released {pacing['smoothReleases']} packets ahead of their pacing deadline.")
        if report.get("capacity_probe") and (actions := event.get("controller_stats")):
            lines.append(f"  - Capacity probes {actions['probeSteps']}, backoffs {actions['probeBackoffs']}.")
        if report.get("second_chance"):
            lines.append(f"  - Sent {event.get('second_chance_sent', 0)} second-chance retransmissions, "
                         f"including {event.get('keyframe_retries', 0)} packets from keyframe batches.")
        if report.get("gradual_rejoin") and (stats := event.get("rejoin_stats")):
            lines.append(f"  - Gradual rejoin started {stats.get('activations', 0)} times, completed "
                         f"{stats.get('completions', 0)} times and deferred {stats.get('deferredSelections', 0)} selections.")
        if report.get("media_recovery"):
            lines.append(f"  - Requested {event.get('keyframe_stats', {}).get('damage', 0)} damage-triggered keyframes.")
        if report.get("hybrid_keyframes") and (stats := event.get("keyframe_stats")):
            lines.append(f"  - Hybrid keyframe requests included {stats['immediate']} immediate and "
                         f"{stats['deferred']} deferred.")
        if replay := event.get("paced_replay_stats"):
            if replay["planned"]:
                lines.append(f"  - Paced replay queued {replay['released']} of {replay['planned']} candidates. "
                             f"{replay['expired']} expired, {replay['skipped']} skipped, {replay['cancelled']} cancelled, "
                             f"{replay.get('withheld', 0)} withheld for capacity.")
        if "verified_video_keyframes" in event:
            lines.append(f"  - {len(event['keyframe_requests'])} recovery requests. "
                         f"{len(event['verified_video_keyframes'])} of {len(event['keyframes'])} encoded "
                         "keyframes matched the decoded video at the receiver.")
        if "analysis_error" in event:
            lines.append(f"  - Media analysis failed for this attempt — {event['analysis_error']}")
    report.update(verified_timeline(sessions, args.seconds))
    lines.append(f"- Verified {report['verified_s']} s of A/V. Longest unverified interval "
                 f"{report['longest_unverified_s']} s including initial connection.")
    first = next((a["first_encoded_frame"] for a in attempts if "first_encoded_frame" in a), None)
    if first is not None:
        episodes = media_interruptions(sessions, first, args.seconds)
        missing = sum(e["missing_frames"] for e in episodes)
        report.update(startup_s=round(first / 30, 3), interruptions=episodes,
                      post_start_unverified_s=round(missing / 30, 3))
        lines.append(f"- First encode at {report['startup_s']} s. Missing or damaged A/V after encoding began "
                     f"totaled {report['post_start_unverified_s']} s.")
    changes = rebind_windows(attempts, sessions, args.seconds)
    report["rebind_recoveries"] = changes
    for change in changes:
        delay = change["delay_s"]
        lines.append(f"- Address change through {change['last_s']} s. " +
                     (f"Fresh verified A/V after {delay} s." if delay is not None else "No verified return."))
        if delay is not None:
            continue
        info = change["diagnosis"]
        best = info["best_run"]
        lines.append(f"  - {info['window_s']} s ({info['window_frames']} source frames) before the next change; "
                     f"a run had to start by frame {info['latest_start_frame']}. " +
                     (f"Best verified run was {best['frames']} of 30 frames from frame {best['first_frame']}, "
                      f"arriving {best['first_s']} s ({info['cause']})." if best else "No verified frames.") +
                     (f" Verified A/V without the window limit at {info['unbounded_av_s']} s."
                      if info["unbounded_av_s"] is not None else ""))
        end = change["last_s"] + info["window_s"]
        packets = unrepaired_packets(args.out / change["folder"], change["start_s"] - 2, end)
        if packets is not None:
            change["packet_window_start_s"] = max(0, change["start_s"] - 2)
            change["unrepaired_packets"] = packets
            if packets:
                lines.append(f"  - {describe_unrepaired(packets)}")
    windows = blackouts(profiles)
    events = []
    for i, (down, up) in enumerate(windows):
        until = windows[i + 1][0] if i + 1 < len(windows) else args.seconds
        if up is None:
            events.append(dict(down_s=down, up_s=None, av_s=None, delay_s=None))
            lines.append(f"- All uplinks lost at {down} s through the end of the trace.")
            continue
        back = next((t for frames in sessions if (t := sustained(frames, up, until)) is not None), None)
        delay = round(back - up, 3) if back is not None else None
        events.append(dict(down_s=down, up_s=up, av_s=back, delay_s=delay))
        lines.append(f"- All uplinks lost at {down} s, restored at {up} s. " +
                     (f"Verified A/V returned after {delay} s." if delay is not None else "No verified return."))
    tail = sustained(sessions[-1], max(0, args.seconds - 2), args.seconds) if sessions else None
    schedule = report.get("expiry_schedule", [])
    if not schedule and report.get("expire_group") is not None:
        schedule = [report["expire_group"]]
    fired = [event["scheduled"] for event in report.get("expiry_events", [])]
    exercised = not report.get("pending_drops") and schedule == fired
    if not exercised:
        lines.append("- Requested setup loss or group expiry did not occur.")
    returns = receiver_returns(report.get("expiry_events", []), sessions, args.seconds)
    report["receiver_returns"] = returns
    for change in returns:
        lines.append(f"- Receiver change at {change['start_s']} s. " +
                     (f"Verified A/V after {change['delay_s']} s." if change["av_s"] is not None else "No verified return."))
    recovered = bool(exercised and attempts and attempts[-1]["status"] == "drained" and tail is not None
                     and all(e["av_s"] is not None for e in events + changes + returns))
    report.update(recoveries=events, recovered=recovered)
    policy = "receiver probes" if report.get("smart_reconnect") else f"retry delay {report['retry_delay']} s"
    lines.append(f"- Recovery check {'PASS' if recovered else 'FAIL'}, {policy}")
    (args.out / "recovery.json").write_text(json.dumps(report, indent=2) + "\n")
    (args.out / "summary.md").write_text("\n".join(lines) + "\n")
    print(*lines[-len(events)-1:], sep="\n", flush=True)
