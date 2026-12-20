import csv
import json
import subprocess
import time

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
    args.expired_at = None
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
            for key in ("keyframe_stats", "paced_replay_stats", "arrival_bytes_per_second", "sender_retransmits", "repair_requests",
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
    report.update(pending_drops=args.pending_drops, expired_at=args.expired_at)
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
    event["first_verified_s"] = sustained(good, 0, float("inf"))
    return good


def sustained(frames, up, until):
    length = 0
    last = -2
    for frame, arrival in sorted(frames.items()):
        if frame / 30 < up or frame / 30 >= until:
            continue
        if frame != last + 1 or arrival - frames[last] > 0.2:
            length = 0
        length += 1
        if length == 30:
            return frames[frame - 29]
        last = frame
    return None


def verified_timeline(sessions, seconds):
    ticks = sorted({i for frames in sessions for i in frames if 0 <= i < seconds * 30})
    stops = [-1, *ticks, seconds * 30]
    longest = max(end - start - 1 for start, end in zip(stops, stops[1:]))
    return dict(verified_s=round(len(ticks) / 30, 3), longest_unverified_s=round(longest / 30, 3))


def rebind_windows(attempts, sessions, seconds):
    groups = []
    for attempt in attempts:
        for event in attempt.get("rebind", []):
            t = event["second"]
            if not groups or t - groups[-1]["last_s"] >= 1:
                groups.append(dict(start_s=t, links=[]))
            group = groups[-1]
            group["last_s"] = t
            group["links"].append(event["link"])
    for i, group in enumerate(groups):
        start = group["last_s"]
        end = groups[i + 1]["start_s"] if i + 1 < len(groups) else seconds
        back = next((t for frames in sessions if (t := sustained(frames, start, end)) is not None), None)
        group.update(av_s=back, delay_s=round(back - start, 3) if back is not None else None)
    return groups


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
            sessions.append(measure(args.out / event["folder"], args.epoch, event))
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
    exercised = not report.get("pending_drops") and (
        report.get("expire_group") is None or report["expired_at"] is not None)
    if not exercised:
        lines.append("- Requested setup loss or group expiry did not occur.")
    recovered = bool(exercised and attempts and attempts[-1]["status"] == "drained" and tail is not None
                     and all(e["av_s"] is not None for e in events + changes))
    report.update(recoveries=events, recovered=recovered)
    policy = "receiver probes" if report.get("smart_reconnect") else f"retry delay {report['retry_delay']} s"
    lines.append(f"- Recovery check {'PASS' if recovered else 'FAIL'}, {policy}")
    (args.out / "recovery.json").write_text(json.dumps(report, indent=2) + "\n")
    (args.out / "summary.md").write_text("\n".join(lines) + "\n")
    print(*lines[-len(events)-1:], sep="\n", flush=True)
