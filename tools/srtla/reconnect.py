import csv
import json
import subprocess
import time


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
    if not arrivals:
        return {}
    event.update(first_frame=min(arrivals), first_delivery_s=min(arrivals.values()),
                 last_delivery_s=max(arrivals.values()))
    sent = pictures(folder / "encoded.ts")
    received = pictures(folder / "received.ts")
    audio = audible(folder / "received.ts")
    good = {i: t for i, t in arrivals.items() if i in audio and i in sent and sent[i] == received.get(i)}
    event["verified_frames"] = len(good)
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
        if "analysis_error" in event:
            lines.append(f"  - Media analysis failed for this attempt — {event['analysis_error']}")
    report.update(verified_timeline(sessions, args.seconds))
    lines.append(f"- Verified {report['verified_s']} s of A/V. Longest unverified interval "
                 f"{report['longest_unverified_s']} s including initial connection.")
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
                     and all(e["av_s"] is not None for e in events))
    report.update(recoveries=events, recovered=recovered)
    policy = "receiver probes" if report.get("smart_reconnect") else f"retry delay {report['retry_delay']} s"
    lines.append(f"- Recovery check {'PASS' if recovered else 'FAIL'}, {policy}")
    (args.out / "recovery.json").write_text(json.dumps(report, indent=2) + "\n")
    (args.out / "summary.md").write_text("\n".join(lines) + "\n")
    print(*lines[-len(events)-1:], sep="\n", flush=True)
