#!/usr/bin/env python3
import argparse
import bisect
import csv
import fcntl
import hashlib
import heapq
import json
import math
import os
import signal
import random
import selectors
import shutil
import socket
import subprocess
import sys
import time
from collections import defaultdict, deque
from contextlib import ExitStack
from pathlib import Path

from field import credits
from hotspot import replay as replay_hotspot
from live_health import monitor
from media_retention import add_media_options, media_session, record_media
from packets import PacketTrace, missing_evidence
from radio import Direction, Tether, TetherDirection, read_trace, roam
from quality import compare, availability, measure_tone
from record import Recorder
from rebind import Rebinder, parse as rebind_events, unavailable
from reconnect import Disconnect, recover
from swift_reconnect import supervisor
from setup_events import FLIGHTS, SetupEvents, wait_for_path

HERE = Path(__file__).resolve().parent
HOST = "127.0.0.1"
SCENARIOS = ("clean", "loss", "handoff", "chaos")
ROUTES = ("walk", "commute", "crowd")
ABR_MODES = ("guarded-fight", "fight", "calibrated", "seeded", "rebound", "surge", "accelerated", "catchup", "belabox", "fixed", "adaptive", "early", "recovery", "roam", "hybrid", "blend", "ladder", "survival")
MODES = ("classic", "experimental", "failover", "retry", "repair", "guarded")


def fixture(path, seconds, paced, bitrate, video, audio_kbps=128):
    picture = (["-stream_loop", "-1", "-i", video.resolve()] if video else
               ["-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=30"])
    if path.suffix == ".mkv":
        subprocess.run(["ffmpeg", "-v", "error", "-y", *picture,
                        "-f", "lavfi", "-i", "sine=frequency=997:sample_rate=48000", "-t", str(seconds),
                        "-map", "0:v:0", "-map", "1:a:0", "-vf", "fps=30,scale=-2:720,format=yuv420p",
                        "-c:v", "libx264", "-threads:v", "2", "-preset", "ultrafast", "-qp", "0", "-bf", "0", "-fflags", "+bitexact",
                        "-c:a", "aac", "-b:a", f"{audio_kbps}k", path], check=True)
        return
    subprocess.run([
        "ffmpeg", "-v", "error", "-y", *picture,
        "-f", "lavfi", "-i", "sine=frequency=997:sample_rate=48000", "-t", str(seconds),
        "-map", "0:v:0", "-map", "1:a:0",
        *(["-vf", "fps=30,scale=-2:720,format=yuv420p"] if video else []),
        "-c:v", "libx264", "-threads:v", "1", "-preset", "veryfast", "-b:v", f"{bitrate}k",
        "-maxrate", f"{int(bitrate * 1.1) if paced else 3500}k", "-bufsize", f"{bitrate // 2 if paced else 1500}k", "-g", "30", "-c:a", "aac", "-b:a", f"{audio_kbps}k",
        *(["-bf", "0"] if paced else ["-muxrate", "4512000"]), "-f", "mpegts", path,
    ], check=True)


def faults(scenario, seconds, seed):
    if scenario == "handoff":
        return [(seconds / 3, seconds / 3 + min(2, seconds / 3), 0)]
    if scenario != "chaos":
        return []
    rng = random.Random(seed)
    windows = []
    t = 1.0
    while t < seconds - 1:
        end = min(t + rng.uniform(0.35, 1.25), seconds - 0.5)
        windows.append((t, end, len(windows) % 2))
        t = end + rng.uniform(0.5, 1.25)
    return windows


def schedule(source, path):
    probe = subprocess.check_output([
        "ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries", "packet=pos,dts_time",
        "-of", "json", source,
    ])
    packets = json.loads(probe)["packets"]
    first = float(packets[0]["dts_time"])
    frames = []
    tail, count = 0, 0
    for i, packet in enumerate(packets):
        start = frames[-1]["end"] if frames else 0
        end = int(packets[i + 1]["pos"]) if i + 1 < len(packets) else source.stat().st_size
        us = round((float(packet["dts_time"]) - first) * 1e6)
        frames.append(dict(us=us, end=end))
        if us < (len(packets) / 30 - 0.5) * 1e6:
            tail += (end - start + 1315) // 1316
        count += (end - start + 1315) // 1316
    path.write_text(json.dumps(frames))
    return count, tail


def playback(path):
    command = ["ffprobe", "-v", "quiet", "-show_frames", "-show_entries",
               "frame=media_type,best_effort_timestamp_time,nb_samples", "-of", "compact=p=0", path]
    ends = {}
    gaps = {"video": 0.0, "audio": 0.0}
    frames = {"video": 0, "audio": 0}
    with subprocess.Popen(command, stdout=subprocess.PIPE, text=True) as proc:
        for line in proc.stdout:
            fields = dict(item.split("=", 1) for item in line.strip().split("|") if "=" in item)
            kind = fields.get("media_type")
            pts = fields.get("best_effort_timestamp_time", "N/A")
            if kind not in gaps or pts == "N/A":
                continue
            start = float(pts)
            gaps[kind] = max(gaps[kind], start - ends.get(kind, start))
            frames[kind] += 1
            ends[kind] = start + (1 / 30 if kind == "video" else int(fields["nb_samples"]) / 48000)
    return {kind: dict(frames=frames[kind], max_missing_ms=round(gaps[kind] * 1000, 2)) for kind in gaps}


def recoveries(profiles):
    events = []
    for name, samples in profiles.items():
        down = None
        previous = None
        for sample in samples:
            if not sample.up_mbps and down is None:
                if previous is not None:
                    previous["next_down"] = sample.second
                down = sample.second
            elif sample.up_mbps and down is not None:
                previous = dict(link=name, down=down, up=sample.second, resumed_ms=None, next_down=None)
                events.append(previous)
                down = None
    return events


def record_forward(pending, enqueued, delivered):
    while pending and pending[0]["next_down"] is not None and delivered >= pending[0]["next_down"]:
        pending.popleft()
    if pending and enqueued >= pending[0]["up"]:
        event = pending.popleft()
        event["resumed_ms"] = round((delivered - event["up"]) * 1000, 1)


def counters():
    return dict(data=0, forwarded=0, lost=0, blackout=0, overflow=0, tail=0, retransmits=0,
                control_drops=0, reverse_drops=0, max_queue_ms=0, bytes_forwarded=0,
                same_link=0, other_link=0, retry_drops=0, nak_packets=0, mtu=0, duplicates=0, held=0)


def belabox(stack, port, log_path):
    with socket.socket(type=socket.SOCK_DGRAM) as reservation:
        reservation.bind((HOST, 0))
        local = reservation.getsockname()[1]
    log = stack.enter_context(log_path.open("w"))
    peer = stack.enter_context(subprocess.Popen(
        [HERE / ".build/peers/belabox", str(local), HOST, str(port)], stderr=log, stdout=log))
    stack.callback(peer.terminate)
    deadline = time.monotonic() + 4
    while "srtla_rec is now running" not in log_path.read_text():
        if peer.poll() is not None or time.monotonic() > deadline:
            raise RuntimeError(f"BELABOX failed to bind, see {log_path.name}")
        time.sleep(0.01)
    return local


def relay(proc, links, args, scenario, profiles, counts, folder, stack):
    names = list(profiles) or ["a", "b"]
    hop_log = None
    if any(isinstance(rows, Tether) for rows in profiles.values()):
        hop_log = csv.writer(stack.enter_context((folder / "hops.csv").open("w", newline="")))
        hop_log.writerow(["second", "hop", "direction", "bytes", "queue_ms", "drop"])
    paths = []
    for name, samples in profiles.items():
        path = {}
        for up in (True, False):
            seed = f"{args.seed}/{name}/{up}"
            path[up] = (TetherDirection(samples, up, seed, hop_log) if isinstance(samples, Tether)
                        else Direction(samples, up, seed))
        paths.append(path)
    events = recoveries(profiles)
    pending = {name: deque() for name in names}
    for event in events:
        pending[event["link"]].append(event)
    recorder = Recorder(names) if args.record else None
    packets = PacketTrace(stack.enter_context((folder / "packets.csv").open("w", newline="")) if args.packets else None)
    timeline = defaultdict(counters)
    with selectors.DefaultSelector() as ready:
        ready.register(proc.stdout, selectors.EVENT_READ, None)
        if not ready.select(8):
            raise TimeoutError("SRTLA listener startup timed out")
        port = int(proc.stdout.readline())
        standbys = deque()
        retired = set()
        split = None
        split_socket = links[names.index(args.expire_link)] if args.expire_link else None
        setup = None
        if args.reconnect:
            setup = SetupEvents(stack.enter_context((folder / "setup.csv").open("w", newline="")), args.pending_drops)
        if args.receiver.startswith("belabox"):
            server = (HOST, belabox(stack, port, folder / "belabox.log"))
            for index, second in enumerate(args.expiries):
                if args.attempt_start <= second:
                    log = "standby.log" if not index else f"standby-{index + 1}.log"
                    standbys.append((second, (HOST, belabox(stack, port, folder / log))))
            proc.stdin.write(b"ready\n")
            proc.stdin.flush()
        else:
            server = (HOST, port)
        for i, link in enumerate(links):
            ready.register(link, selectors.EVENT_READ, i)
        rebinder = None
        if args.rebind:
            rebinder = Rebinder(rebind_events(args.rebind, names), names, ready, server,
                                resume=getattr(args, "attempt_start", 0))
            stack.callback(rebinder.close)
            stack.callback(rebinder.export, folder, folder / "belabox.log")
        peers = [None] * len(links)
        rng = random.Random(args.seed)
        windows = faults(scenario, args.seconds, args.seed)
        due = []
        serial = 0
        start = getattr(args, "epoch", None)
        connected = False
        sequence = None
        deadline = time.monotonic() + args.seconds + args.latency / 1000 + 12
        if args.reconnect:
            deadline = start + args.seconds + args.latency / 1000 + 5
        ends = [window[1] for window in windows]
        while True:
            now = time.monotonic()
            if now > deadline:
                write_timeline(folder, names, timeline, None)
                raise TimeoutError("Timed out waiting for delivered media")
            if standbys and now - start >= standbys[0][0]:
                scheduled, standby = standbys.popleft()
                if args.expire_link:
                    split = standby
                else:
                    retired.add(server)
                    server = standby
                    if rebinder:
                        rebinder.change_server(server)
                if setup.registered and (not args.expire_link or args.expire_link in setup.registered):
                    args.expiry_events.append(dict(scheduled=scheduled, fired=round(now - start, 4),
                                                   attempt=folder.name))
                    setup.registered.clear()
            if rebinder:
                rebinder.tick(start)
            while due and due[0][0] <= now:
                _, _, sock, packet, dest, link, tail, enqueued = heapq.heappop(due)
                if dest in retired:
                    dest = server
                if split and dest == server and sock is split_socket:
                    sock.sendto(packet, split)
                elif rebinder and dest == server:
                    rebinder.send(links.index(sock), packet)
                else:
                    sock.sendto(packet, dest)
                if dest != server and start is not None and packet[:2] == b"\x80\x03":
                    i = links.index(sock)
                    timeline[int(now - start), i]["nak_packets"] += 1
                    packets.nak(now - start, names[i], packet, sequence)
                if recorder and dest != server:
                    recorder.observe(now, names[links.index(sock)], False, packet, len(packet) + 28)
                if link is not None:
                    row = timeline[int(now - start), link]
                    record_forward(pending[names[link]], enqueued, now - start)
                    row["forwarded"] += 1
                    row["bytes_forwarded"] += len(packet) + 28
                    row["tail"] += int(tail)
            wait = min(0.05, max(0, due[0][0] - now)) if due else 0.05
            for key, _ in ready.select(wait):
                if key.data is None:
                    output = proc.stdout.readline()
                    if not output:
                        write_timeline(folder, names, timeline, None)
                        messages = (folder / "stream.log").read_text(errors="replace").splitlines()
                        if "SRTLA group expired" in messages:
                            reason = "SRTLA group expired"
                        elif "SRTLA group creation rejected" in messages:
                            reason = "SRTLA group creation rejected"
                        elif "SRT disconnected" in messages or "Connection was broken" in messages:
                            reason = "SRT disconnected before media drained"
                        elif "connect timer expired" in messages or "Recovery window ended" in messages:
                            reason = messages[-1]
                        else:
                            raise RuntimeError("Transport ended before media drained")
                        error = Disconnect(reason)
                        if args.smart_reconnect:
                            error.at = time.monotonic() - start
                            wait = args.supervisor.wait if args.swift_reconnect else wait_for_path
                            budget = min(5.5 if args.swift_reconnect else 5, args.seconds - error.at)
                            error.path = wait(server, names, paths, start, budget)
                        raise error
                    result = json.loads(output)
                    stats = []
                    for i, name in enumerate(names):
                        rows = [r for (second, index), r in timeline.items() if index == i]
                        totals = {k: sum(row[k] for row in rows) for k in counters()}
                        totals["max_queue_ms"] = max((r["max_queue_ms"] for r in rows), default=0)
                        stats.append(dict(name=name, restarts=result["relay_restarts"][i], **totals))
                    result.update(links=stats, outages=windows, recoveries=events, retransmits=sum(x["retransmits"] for x in stats))
                    if recorder:
                        budgets = {name: (samples[0].up_mbps, samples[0].down_mbps, samples[0].queue_kb)
                                   for name, samples in profiles.items()}
                        recorder.export(folder, budgets, args.seconds)
                    if rebinder:
                        result["rebind"] = rebinder.summary()
                    write_timeline(folder, names, timeline, result)
                    return result
                i = key.data
                sock = key.fileobj
                if rebinder and rebinder.owns(sock):
                    received = rebinder.read(sock)
                    if received is None:
                        continue
                    packet, addr, sock = received[1], server, links[i]
                else:
                    packet, addr = sock.recvfrom(2048)
                if split and names[i] == args.expire_link:
                    if addr == server:
                        continue
                    if addr == split:
                        addr = server
                if addr in retired:
                    continue
                upstream = addr != server
                if upstream:
                    peers[i] = addr
                    if packet[:2] == b"\x80\x00":
                        sequence = int.from_bytes(packet[24:28], "big")
                dest = server if upstream else peers[i]
                payload = upstream and packet[0] < 128
                index = int.from_bytes(packet[:4], "big") - sequence if payload else None
                if counts:
                    data = payload and 0 <= index < counts[0]
                else:
                    data = payload and not (len(packet) == 204 and packet[16:20] == b"\x47\x1f\xff\x10")
                now = time.monotonic()
                if data and args.swift_reconnect and not connected:
                    args.supervisor.send(b"connected")
                    connected = True
                if data and start is None:
                    start = now
                t = now - start if start else 0
                if recorder and upstream:
                    recorder.observe(now, names[i], True, packet, len(packet) + 28)
                row = timeline[int(t), i]
                if data:
                    row["data"] += 1
                j = bisect.bisect_right(ends, t)
                reason = None
                delay = 0.01
                if paths:
                    if start is None:
                        delay = paths[i][upstream].samples[0].rtt_ms / 2000
                    else:
                        reason, delay, queue = paths[i][upstream].send(t, len(packet) + 28)
                        if data:
                            row["max_queue_ms"] = max(row["max_queue_ms"], round(queue * 1000, 2))
                elif j < len(windows) and t >= windows[j][0] and i == windows[j][2]:
                    reason = "blackout"
                elif scenario in ("loss", "chaos"):
                    delay = (0.012, 0.035)[i] + rng.uniform(0, 0.012)
                    if data and 0.5 < t < args.seconds - 0.5 and rng.random() < 0.025:
                        reason = "lost"
                if setup and packet[:2] in (b"\x80\x00", b"\x92\x00", b"\x92\x01", b"\x92\x02",
                                            b"\x92\x10", b"\x92\x11", b"\x92\x12"):
                    reason = setup.observe(t, names[i], upstream, packet, reason)
                if data:
                    packets.attempt(t, names[i], index, bool(packet[4] & 4), reason, row)
                if reason:
                    if data:
                        row[reason] += 1
                    elif not payload:
                        row["control_drops" if upstream else "reverse_drops"] += 1
                    continue
                if paths and data:
                    path = paths[i][True]
                    row["held"] += int(path.held)
                    if path.duplicate:
                        serial += 1
                        row["duplicates"] += 1
                        heapq.heappush(due, (now + delay + 0.035, serial, sock, packet, dest, None, False, t))
                serial += 1
                heapq.heappush(due, (now + delay, serial, sock, packet, dest,
                                     i if data else None, data and (index >= counts[1] if counts else t >= args.seconds - 0.5), t))


def write_timeline(folder, names, timeline, result):
    with (folder / "timeline.csv").open("w", newline="") as file:
        writer = csv.writer(file)
        writer.writerow(["second", "link", *counters()])
        duration = len(result["source_per_second"]) if result else 0
        for second in range(max(max((t for t, _ in timeline), default=0) + 1, duration)):
            for i, name in enumerate(names):
                writer.writerow([second, name, *timeline[second, i].values()])
    if not result:
        return
    with (folder / "delivery.csv").open("w", newline="") as file:
        writer = csv.writer(file)
        writer.writerow(["source_second", "sent", "received", "missing", "max_gap_ms"])
        for t, sent in enumerate(result["source_per_second"]):
            delivered = result["delivered_per_second"][t]
            writer.writerow([t, sent, delivered, sent - delivered, round(result["gap_ms_per_second"][t], 2)])


def media_source(args):
    return args.reference or args.out / ("reference.mkv" if args.abr else "source.ts")


def transport(args, scenario, profiles, counts, folder):
    folder.mkdir(exist_ok=True)
    source = media_source(args)
    output = folder / "received.ts"
    for artifact in ("controller.csv", "live-health.csv", "live-decoder.log", "hotspot-1.csv", "hotspot-2.csv", "hotspot-3.csv", "hops.csv", "setup.csv", "standby.log", "rebind.json", "rebind.csv", "arrivals.csv", "adaptive.csv", "packets.csv", "missing.csv", "quality.json", "comparison.png", "quality.log", "quality.csv", "encoded.ts", "bitrate.csv", "received.ts", "decode.log", "audio.log", "timeline.csv", "delivery.csv"):
        (folder / artifact).unlink(missing_ok=True)
    with ExitStack() as stack:
        if args.live_health:
            stack.enter_context(monitor(folder, HERE / ".build/health"))
        links = [stack.enter_context(socket.socket(type=socket.SOCK_DGRAM)) for _ in range(len(profiles) or 2)]
        for link in links:
            link.bind((HOST, 0))
        command = [args.reuse_build or HERE / ".build/release/Harness", source, output, str(args.latency), args.mode,
                   "live" if args.abr else args.out / "frames.json" if profiles else "-",
                   *(str(link.getsockname()[1]) for link in links)]
        env = dict(os.environ, HARNESS_BELABOX=str(int(args.receiver.startswith("belabox"))))
        env["HARNESS_HANDSHAKE"] = str(int(args.retry_handshake))
        env["HARNESS_GROUP"] = str(int(args.recover_group))
        env["HARNESS_RESUME_REPAIR"] = str(int(args.resume_repair or args.paced_replay or args.capacity_replay or args.link_replay))
        env["HARNESS_GRADUAL_REJOIN"] = str(int(args.gradual_rejoin))
        env["HARNESS_PRIORITY_RETRIES"] = str(int(args.priority_retries))
        env["HARNESS_DELIVERY_AWARE"] = str(int(args.delivery_aware))
        env["HARNESS_DELIVERY_LOG"] = str(int(args.delivery_log))
        env["HARNESS_CONDITIONAL_PACING"] = str(int(args.conditional_pacing))
        env["HARNESS_KEYFRAME_PACING"] = str(int(args.keyframe_pacing))
        env["HARNESS_PACE_BURSTS"] = str(int(args.pace_bursts))
        env["HARNESS_HYBRID_PACING"] = str(int(args.hybrid_pacing))
        env["HARNESS_PACING_RATE"] = str(args.pacing_rate or "")
        env["HARNESS_PACING_HOLD_MS"] = str(args.pacing_hold_ms or "")
        env["HARNESS_DEADLINE_DRAIN"] = str(int(args.deadline_drain))
        env["HARNESS_SMOOTH_DEADLINES"] = str(int(args.smooth_deadlines))
        env["HARNESS_CAPACITY_PROBE"] = str(int(args.capacity_probe))
        env["HARNESS_FAST_RELEASE"] = str(int(args.fast_release))
        env["HARNESS_RESTORE_PEAK"] = str(int(args.restore_peak))
        env["HARNESS_ADAPTIVE_PACING"] = str(int(args.adaptive_pacing))
        env["HARNESS_EMERGENCY_CUT"] = str(int(args.emergency_cut))
        env["HARNESS_SECOND_CHANCE"] = str(int(args.second_chance))
        env["HARNESS_ADAPTIVE_HEALTH"] = str(int(args.adaptive_health))
        env["HARNESS_MEDIA_RECOVERY"] = str(int(args.media_recovery))
        env["HARNESS_CONFIRMED_RETRIES"] = {None: "auto", True: "on", False: "off"}[args.confirmed_retries]
        env["HARNESS_LOW_DELAY_RETRIES"] = str(int(args.low_delay_retries))
        env["HARNESS_EARLY_FAILOVER"] = str(int(args.early_failover))
        env["HARNESS_LINK_REPLAY"] = str(int(args.link_replay))
        env["HARNESS_HYBRID_KEYFRAMES"] = str(int(args.hybrid_keyframes))
        env["HARNESS_CAPACITY_REPLAY"] = str(int(args.capacity_replay))
        env["HARNESS_SETTLED_KEYFRAMES"] = str(int(args.settled_keyframes))
        env["HARNESS_PACED_REPLAY"] = str(int(args.paced_replay or args.capacity_replay or args.link_replay))
        env["HARNESS_RECOVERY_KEYFRAMES"] = str(int(args.recovery_keyframes or args.settled_keyframes))
        env["HARNESS_KEYFRAME_SECONDS"] = str(args.keyframe_seconds)
        env["HARNESS_RAPID_REG"] = str(int(args.rapid_registration))
        env["HARNESS_ADAPTIVE_REG"] = str(int(args.adaptive_registration))
        env["HARNESS_REFRESH"] = str(int(args.refresh_registration))
        env["HARNESS_PACKETS"] = str(int(args.packets))
        if args.reconnect:
            env.update(HARNESS_RECOVERY="1", HARNESS_EPOCH=str(args.epoch))
        if args.abr:
            env["HARNESS_ENCODER_LIMIT"] = ",".join(map(str, args.encoder_limit or []))
            env.update(HARNESS_ABR=args.abr, HARNESS_KBPS=str(args.video_kbps), HARNESS_SECONDS=str(args.seconds),
                       HARNESS_VIDEO_ENCODER=args.video_encoder,
                       HARNESS_ENCODER=str(args.encoder_binary.resolve()))
        if args.receiver.endswith("patched"):
            env["HARNESS_PATCHED"] = str(HERE / ".build/peers/patched")
        with (folder / "stream.log").open("w") as log, subprocess.Popen(
            command, stdout=subprocess.PIPE, stdin=subprocess.PIPE, stderr=log, env=env, start_new_session=True
        ) as proc:
            try:
                result = relay(proc, links, args, scenario, profiles, counts, folder, stack)
                if proc.wait(timeout=4):
                    raise RuntimeError("Transport failed")
            finally:
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                except PermissionError:
                    if proc.poll() is None:
                        proc.kill()
    if args.hotspot_probes and not args.reconnect:
        replay_hotspot(folder, profiles, args.seed, 0, args.seconds)
    return result


def run(args, scenario, profiles, counts):
    folder = args.out / scenario
    result = transport(args, scenario, profiles, counts, folder)
    source = media_source(args)
    output = folder / "received.ts"
    if args.packets:
        with (folder / "missing.csv").open() as ranges, (folder / "packets.csv").open() as events:
            result["missing_evidence"] = missing_evidence(ranges, events)
        if sum(result["missing_evidence"].values()) != result["sent"] - result["received"]:
            raise ValueError("Missing sequence ranges do not match the receiver count")
    links = result["links"]
    checks = dict(complete=result["sent"] == result["received"], identical=result["identical"],
                  continuous=result["max_gap_ms"] < 100, on_time=result["p95_ms"] <= args.latency + 150,
                  bonded=all(s["forwarded"] > 0 for s in links),
                  recovered=all(s["tail"] > 0 for s in links if not profiles or profiles[s["name"]][-1].up_mbps))
    if profiles:
        if args.abr:
            with (folder / "bitrate.csv").open() as file:
                rows = list(csv.DictReader(file))
            rates = [int(row["target_kbps"]) for row in rows]
            result["bitrate"] = dict(min_kbps=min(rates), max_kbps=max(rates),
                                     changes=sum(a != b for a, b in zip(rates, rates[1:])),
                                     ts_kbps=round((folder / "encoded.ts").stat().st_size * 8 / args.seconds / 1000),
                                     max_encode_lag_ms=max(int(row["late_ms"]) for row in rows))
            result["bitrate"].update(keyframes=sum(row["keyframe"] == "1" for row in rows),
                                     keyframe_requests=sum(row["keyframe_requested"] == "1" for row in rows))
            tiers = [int(row["tier"]) for row in rows]
            result["bitrate"].update(tier_frames=[tiers.count(i) for i in range(4)],
                                     tier_changes=sum(a != b for a, b in zip(tiers, tiers[1:])))
            checks["schedule"] = len(rows) == args.seconds * 30
        else:
            checks["schedule"] = counts[0] == result["sent"]
        checks["rejoined"] = all(event["resumed_ms"] is not None for event in result["recoveries"])
        result["playback"] = playback(output)
        checks["audio_continuity"] = (result["playback"]["audio"]["frames"] > 0 and
                                      result["playback"]["audio"]["max_missing_ms"] < 100)
    if "rebind" in result:
        rebound = result["rebind"]
        checks["rebind_recognized"] = 0 < rebound["scheduled"] == rebound["fired"] == rebound["recognized"]
    if scenario in ("loss", "chaos"):
        checks["loss_injected"] = sum(s["lost"] for s in links) > 0
    if result["outages"]:
        checks["outage_exercised"] = sum(s["blackout"] for s in links) > 0
    with (folder / "decode.log").open("w") as log:
        decoded = subprocess.run([
            "ffmpeg", "-nostats", "-xerror", "-i", output, "-map", "0:v:0", "-map", "0:a:0",
            "-fps_mode:v", "passthrough", "-enc_time_base:v", "demux",
            "-af", "silencedetect=noise=-45dB:d=0.1", "-progress", "pipe:1", "-f", "null", "-",
        ], stdout=subprocess.PIPE, stderr=log, text=True)
    progress = dict(line.split("=", 1) for line in decoded.stdout.splitlines() if "=" in line)
    result["frames"] = int(progress.get("frame", 0))
    encoded = folder / "encoded.ts" if args.abr else source
    expected_frames = args.seconds * 30
    if args.abr in ("ladder", "survival"):
        expected_frames = playback(encoded)["video"]["frames"]
    result["expected_frames"] = expected_frames
    checks["decoded"] = decoded.returncode == 0 and result["frames"] == expected_frames and expected_frames > 0
    if checks["decoded"]:
        checks["tone"] = "silence_start" not in (folder / "decode.log").read_text()
    else:
        with (folder / "audio.log").open("w") as log:
            audio = subprocess.run([
                "ffmpeg", "-nostats", "-i", output, "-map", "0:a:0", "-af",
                "aresample=48000:async=1,silencedetect=noise=-45dB:d=0.1", "-f", "null", "-",
            ], stderr=log)
        checks["tone"] = audio.returncode == 0 and "silence_start" not in (folder / "audio.log").read_text()
    try:
        result["audio"] = measure_tone(encoded, output, args.seconds)
        checks["tone"] = checks["tone"] and result["audio"]["longest_quiet_ms"] < 100
    except (subprocess.CalledProcessError, ValueError, KeyError, IndexError):
        checks["tone"] = False
    try:
        quality, wire = compare(folder, args.seconds, encoded, source if args.abr else args.video)
        quality.update(availability(encoded, output, wire))
        result["quality"] = quality
        checks["picture"] = quality["impaired_slots"] == 0
    except (subprocess.CalledProcessError, ValueError, KeyError, IndexError) as error:
        result["quality_error"] = f"{type(error).__name__} (see quality.log)"
        checks["picture"] = False
    if "quality" in result:
        (folder / "quality.json").write_text(json.dumps(result["quality"], indent=2) + "\n")
    return dict(scenario=scenario, checks=checks, passed=all(checks.values()), **result)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--reuse-build", type=Path, nargs="?", const=HERE / ".build/release/Harness",
                        help="Use an already built harness and peers for a batch")
    choice = parser.add_mutually_exclusive_group()
    choice.add_argument("--only", choices=SCENARIOS + ROUTES)
    choice.add_argument("--irl", action="store_true")
    choice.add_argument("--trace", type=Path)
    choice.add_argument("--soak", action="store_true")
    registration = parser.add_mutually_exclusive_group()
    parser.add_argument("--gradual-rejoin", action="store_true", help="Limit returning paths until their probes are acknowledged")
    parser.add_argument("--priority-retries", action="store_true", help="Prioritize keyframes and audio within the retry budget")
    parser.add_argument("--delivery-aware", action="store_true", help="Adapt Surge to acknowledged delivery under pressure")
    parser.add_argument("--delivery-log", action="store_true", help="Log delivery feedback without enabling adaptive cuts")
    parser.add_argument("--keyframe-pacing", action="store_true", help="Spread keyframe bursts across sender ticks")
    parser.add_argument("--pace-bursts", action="store_true", help="Extend keyframe pacing to queues of 64 kB or more")
    parser.add_argument("--conditional-pacing", action="store_true", help="Pace bursts only after sustained delivery")
    parser.add_argument("--hybrid-pacing", action="store_true", help="Enable adaptive pacing only during congestion")
    parser.add_argument("--pacing-rate", type=float)
    parser.add_argument("--pacing-hold-ms", type=int)
    parser.add_argument("--deadline-drain", action="store_true")
    parser.add_argument("--smooth-deadlines", action="store_true", help="Start draining bursts before their pacing deadline")
    parser.add_argument("--capacity-probe", action="store_true", help="Probe for recovered capacity during bitrate restoration")
    parser.add_argument("--fast-release", action="store_true", help="Lift the emergency cap faster after confirmed delivery")
    parser.add_argument("--restore-peak", action="store_true", help="Probe toward the previous bitrate after fast release")
    parser.add_argument("--adaptive-pacing", action="store_true", help="Adjust burst pacing to delivery and latency headroom")
    parser.add_argument("--emergency-cut", action="store_true", help="Temporarily lower video requests on rapid overload")
    parser.add_argument("--live-health", action="store_true", help="Decode received media continuously and log causal alerts")
    parser.add_argument("--hotspot-probes", action="store_true", help="Estimate Wi-Fi and upstream health using simulated echo replies")
    parser.add_argument("--second-chance", action="store_true", help="Retry overdue retransmissions within playout budget")
    parser.add_argument("--adaptive-health", action="store_true", help="Score path loss, RTT variation and silence")
    parser.add_argument("--media-recovery", action="store_true", help="Request a keyframe after probable frame damage")
    parser.add_argument("--confirmed-retries", action=argparse.BooleanOptionalAction, default=None,
                        help="Override the replay policy's preference for registration-confirmed retry paths")
    parser.add_argument("--low-delay-retries", action="store_true",
                        help="Give lower RTT paths extra weight when retransmitting")
    parser.add_argument("--early-failover", action="store_true",
                        help="React to an earlier combination of link losses and silence")
    replay = parser.add_mutually_exclusive_group()
    replay.add_argument("--resume-repair", action="store_true")
    replay.add_argument("--paced-replay", action="store_true")
    replay.add_argument("--capacity-replay", action="store_true")
    replay.add_argument("--link-replay", action="store_true")
    keyframes = parser.add_mutually_exclusive_group()
    keyframes.add_argument("--recovery-keyframes", action="store_true")
    keyframes.add_argument("--settled-keyframes", action="store_true")
    keyframes.add_argument("--hybrid-keyframes", action="store_true")
    parser.add_argument("--keyframe-seconds", type=int, choices=(1, 2), default=1)
    registration.add_argument("--rapid-registration", action="store_true")
    registration.add_argument("--adaptive-registration", action="store_true")
    parser.add_argument("--retry-handshake", action="store_true")
    parser.add_argument("--recover-group", action="store_true")
    parser.add_argument("--drop-setup", choices=FLIGHTS, action="append", default=[])
    parser.add_argument("--expire-group", dest="expiries", type=float, action="append", default=[], metavar="SECOND")
    parser.add_argument("--expire-link", metavar="LINK")
    parser.add_argument("--swift-reconnect", action="store_true")
    parser.add_argument("--smart-reconnect", action="store_true")
    registration.add_argument("--refresh-registration", action="store_true", help="Probe silent paths with a rate-limited SRTLA registration")
    parser.add_argument("--reconnect", action="store_true", help="Retry disconnected live sessions on the original trace clock")
    parser.add_argument("--retry-delay", type=float, help="Seconds after each failure before retrying (default 5)")
    parser.add_argument("--rebind", action="append", metavar="SECONDS:LINK[@IPV4],...",
                        help="Move a link's receiver-facing UDP source to a new port, or a new local IPv4, at media time SECONDS")
    parser.add_argument("--links", type=int, choices=[2, 3], default=3)
    parser.add_argument("--record", action="store_true")
    parser.add_argument("--packets", action="store_true", help="Log send attempts, received NAK ranges and missing message ranges")
    parser.add_argument("--video-encoder", choices=("x264", "videotoolbox"), default="x264")
    parser.add_argument("--encoder-binary", type=Path, default=HERE / ".build/encode")
    parser.add_argument("--abr", choices=ABR_MODES)
    parser.add_argument("--receiver", choices=["stock", "patched", "belabox", "belabox-patched"], default="stock")
    parser.add_argument("--video", type=Path, help="Local video for a frame-paced route")
    parser.add_argument("--reference", type=Path, help="Reuse a lossless reference.mkv from a live run")
    parser.add_argument("--audio-kbps", type=int, help="AAC tone target for generated street fixtures (default 128)")
    parser.add_argument("--encoder-limit", nargs=3, metavar=("START", "STOP", "KBPS"),
                        help="Diagnostic video ceiling in a fixed source-time interval, in seconds")
    parser.add_argument("--video-kbps", type=int, default=3200)
    parser.add_argument("--seconds", type=int)
    parser.add_argument("--latency", type=int, default=1000)
    parser.add_argument("--seed", type=int, default=7)
    parser.add_argument("--mode", choices=MODES, default="classic")
    parser.add_argument("--out", type=Path)
    parser.add_argument("--check", action="store_true")
    parser.add_argument("--list", action="store_true")
    add_media_options(parser)
    args = parser.parse_args()
    if args.media_recovery and not args.recovery_keyframes:
        parser.error("--media-recovery requires --recovery-keyframes")
    if args.conditional_pacing and (not args.pace_bursts or args.adaptive_pacing or args.smooth_deadlines or
                                    args.pacing_rate or args.pacing_hold_ms or args.deadline_drain):
        parser.error("--conditional-pacing requires --pace-bursts without pacing overrides")
    if args.hybrid_pacing and not args.adaptive_pacing:
        parser.error("--hybrid-pacing requires --adaptive-pacing")
    if args.pacing_hold_ms is not None and not 1 <= args.pacing_hold_ms <= args.latency / 2:
        parser.error("--pacing-hold-ms must be positive and at most half the SRT latency")
    if args.pacing_rate is not None and not 1 <= args.pacing_rate <= 4:
        parser.error("--pacing-rate requires a multiplier between 1 and 4")
    if (args.pacing_rate or args.pacing_hold_ms or args.deadline_drain) and (
            not args.keyframe_pacing or args.adaptive_pacing or args.smooth_deadlines):
        parser.error("Fixed hold and deadline drain need keyframe pacing without adaptive or smooth deadlines")
    if args.smooth_deadlines and not args.keyframe_pacing:
        parser.error("--smooth-deadlines requires --keyframe-pacing")
    if args.capacity_probe and not args.restore_peak:
        parser.error("--capacity-probe requires --restore-peak")
    if args.restore_peak and not args.fast_release:
        parser.error("--restore-peak requires --fast-release")
    if args.fast_release and not args.emergency_cut:
        parser.error("--fast-release requires --emergency-cut")
    if args.adaptive_pacing and (not args.pace_bursts or args.abr != "surge"):
        parser.error("--adaptive-pacing requires --pace-bursts and --abr surge")
    if (args.delivery_aware or args.delivery_log or args.emergency_cut) and args.abr != "surge":
        parser.error("Delivery feedback and emergency cuts require --abr surge")
    if args.pace_bursts and not args.keyframe_pacing:
        parser.error("--pace-bursts requires --keyframe-pacing")
    if args.keyframe_pacing and (not args.abr or args.mode == "experimental"):
        parser.error("--keyframe-pacing requires --abr and the Swift sender")
    if args.live_health and (not args.abr or args.abr in ("ladder", "survival")):
        parser.error("--live-health requires a full-frame --abr encoder")
    if args.gradual_rejoin and args.mode not in ("retry", "failover", "guarded", "repair"):
        parser.error("--gradual-rejoin requires link health tracking")
    if args.priority_retries and not (args.second_chance and args.abr):
        parser.error("--priority-retries requires --second-chance and --abr")
    if args.second_chance and args.mode == "experimental":
        parser.error("--second-chance requires the Swift sender")
    if args.adaptive_health and args.mode not in ("retry", "failover", "guarded", "repair"):
        parser.error("--adaptive-health requires link health tracking")
    if args.confirmed_retries is not None and not (args.rapid_registration or args.adaptive_registration or
                                               args.refresh_registration or args.recover_group):
        parser.error("--confirmed-retries and --no-confirmed-retries require registration refresh")
    if args.low_delay_retries and args.mode not in ("retry", "guarded", "repair"):
        parser.error("--low-delay-retries requires a mode with alternate retransmissions")
    if args.early_failover and args.mode not in ("retry", "failover", "guarded", "repair"):
        parser.error("--early-failover requires a mode with link health tracking")
    if (args.resume_repair or args.paced_replay or args.capacity_replay or args.link_replay) and not args.rapid_registration:
        parser.error("Replay options require --rapid-registration")
    if (args.recovery_keyframes or args.settled_keyframes or args.hybrid_keyframes or args.keyframe_seconds != 1) and not args.abr:
        parser.error("Keyframe options require a live --abr encoder")
    if args.recover_group and not (args.refresh_registration or args.rapid_registration):
        args.adaptive_registration = True
    args.expire_group = args.expiries[0] if args.expiries else None
    if args.expire_link and len(args.expiries) > 1:
        parser.error("--expire-link supports a single receiver change")
    if (args.smart_reconnect or args.expire_group is not None) and not (
            args.reconnect and args.receiver.startswith("belabox")):
        parser.error("--smart-reconnect and --expire-group need --reconnect and a BELABOX receiver")
    if args.expire_link is not None and (args.expire_group is None or args.rebind):
        parser.error("--expire-link requires --expire-group without --rebind")
    if args.video_encoder != "x264" and (not args.abr or args.abr in ("ladder", "survival")):
        parser.error("--video-encoder videotoolbox needs a full-frame --abr")
    if args.drop_setup and not args.reconnect:
        parser.error("--drop-setup needs --reconnect")
    if args.swift_reconnect and not args.smart_reconnect:
        parser.error("--swift-reconnect requires --smart-reconnect")
    if args.smart_reconnect and args.retry_delay is not None:
        parser.error("Choose --smart-reconnect or --retry-delay")
    if args.retry_delay is not None and (not args.reconnect or not 0 <= args.retry_delay <= 60):
        parser.error("--retry-delay needs --reconnect and a value between 0 and 60 seconds")
    if args.reconnect and (not args.trace or not args.abr or args.abr in ("ladder", "survival") or args.record):
        parser.error("--reconnect needs --trace and a full-frame --abr without --record")
    if args.list:
        print(*SCENARIOS, *ROUTES, sep="\n")
        return 0
    paced = bool(args.soak or args.irl or args.trace or args.only in ROUTES)
    if (args.abr or args.record) and not paced:
        parser.error("--abr and --record need --irl, --trace or a street route")
    if args.out is None:
        args.out = HERE / "report" / ("irl" if paced else "")
    if args.audio_kbps is not None and (not paced or args.reference or not 32 <= args.audio_kbps <= 192):
        parser.error("--audio-kbps requires a generated street fixture and 32–192 kbps")
    if args.reference:
        if not args.abr or args.video or not args.reference.is_file() or args.reference.suffix != ".mkv":
            parser.error("--reference requires --abr and an existing harness MKV instead of --video")
        args.reference = args.reference.resolve()
    if args.video and (not paced or not args.video.is_file() or
                       args.video.resolve() in [(args.out / file).resolve() for file in ("source.ts", "reference.mkv")]):
        parser.error("--video requires an existing local file outside the source.ts output and an IRL route")
    if args.seconds is None:
        args.seconds = 300 if args.soak else 24 if paced else 6
    if args.encoder_limit:
        try:
            start, stop, rate = args.encoder_limit
            first, end = [math.ceil(round(float(t) * 30, 6)) for t in (start, stop)]
            rate = int(rate)
        except (OverflowError, ValueError):
            parser.error("--encoder-limit requires start and stop seconds and an integer rate")
        if not args.abr or args.abr in ("ladder", "survival") or not 0 <= first < end <= args.seconds * 30 or not 500 <= rate <= args.video_kbps:
            parser.error("--encoder-limit needs full-frame --abr, a valid interval and 500 kbps through the target")
        args.encoder_limit = [first, end, rate]
    if any(not 0 < t < args.seconds for t in args.expiries) or args.expiries != sorted(set(args.expiries)):
        parser.error("--expire-group times must increase strictly inside the trace")
    if not 500 <= args.video_kbps <= 15000 or (not paced and args.video_kbps != 3200):
        parser.error("--video-kbps needs an IRL route and a rate between 500 and 15000")
    scenarios = ROUTES if args.irl else SCENARIOS
    if args.trace or args.only:
        scenarios = ["trace" if args.trace else args.only]
    if args.soak:
        if not 15 <= args.seconds <= 28800:
            parser.error("Use 15–28800 seconds per continuous soak")
        args.out.mkdir(parents=True, exist_ok=True)
        args.trace = args.out / "soak.csv"
        roam(args.trace, args.seconds, args.seed, args.links)
        scenarios = ["soak"]
    profiles = {}
    if paced:
        try:
            for name in scenarios:
                profiles[name] = read_trace(args.trace or HERE / "routes" / f"{name}.csv", args.seconds)
        except (ValueError, OSError) as exc:
            parser.error(str(exc))
    if not 3 <= args.seconds <= (28800 if args.soak or args.trace else 3600) or not 120 <= args.latency <= 10000:
        parser.error("Use up to 3600 seconds per built-in route or 28800 for traces, and 120–10000 ms latency")
    if args.hotspot_probes and not any(isinstance(rows, Tether) for links in profiles.values() for rows in links.values()):
        parser.error("--hotspot-probes requires a trace with a .wifi tether")
    if args.expire_link is not None and args.expire_link not in profiles["trace"]:
        parser.error("--expire-link must name a link in the trace")
    if args.rebind:
        try:
            events = [event for name in scenarios for event in rebind_events(args.rebind, list(profiles.get(name, {})) or ["a", "b"])]
        except ValueError as exc:
            parser.error(str(exc))
        if not events or max(event.second for event in events) >= args.seconds:
            parser.error("--rebind needs at least one event before --seconds")
        if problems := unavailable(events):
            parser.error("Cannot bind --rebind address " + "; ".join(problems))
    with media_session(args):
        return run_scenarios(args, parser, paced, scenarios, profiles)


def run_scenarios(args, parser, paced, scenarios, profiles):
    (HERE / ".build").mkdir(exist_ok=True)
    with (HERE / ".build" / "harness.lock").open("a") as lock:
        if not args.reuse_build:
            fcntl.flock(lock, fcntl.LOCK_EX)
            subprocess.run([HERE / "build.sh", "live" if args.abr else "fixed"], check=True)
            if args.receiver != "stock":
                subprocess.run([HERE / "peers.sh", args.receiver], check=True)
    args.out.mkdir(parents=True, exist_ok=True)
    source_path = media_source(args)
    if args.reference:
        meta = json.loads(subprocess.check_output([
            "ffprobe", "-v", "error", "-show_entries", "stream=codec_name,avg_frame_rate,pix_fmt:format=duration",
            "-of", "json", source_path,
        ]))
        streams = meta["streams"]
        if (len(streams) != 2 or streams[0].get("avg_frame_rate") != "30/1" or
                streams[0].get("pix_fmt") != "yuv420p" or streams[1].get("codec_name") != "aac" or
                abs(float(meta["format"]["duration"]) - args.seconds) > 0.1):
            parser.error("--reference must be a harness 30 fps YUV420P/AAC clip matching --seconds")
    else:
        if source_path.is_symlink():
            parser.error("Refusing to overwrite a linked fixture")
        fixture(source_path, args.seconds, paced, args.video_kbps, args.video, args.audio_kbps or 128)
    if args.abr:
        counts = None
    elif paced:
        counts = schedule(source_path, args.out / "frames.json")
    else:
        counts = ((source_path.stat().st_size + 1127) // 1128, (args.seconds - 0.5) * 500)
    with source_path.open("rb") as source:
        digest = hashlib.sha256()
        for block in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(block)
    results = []
    report = dict(pacing_rate=args.pacing_rate, pacing_hold_ms=args.pacing_hold_ms, deadline_drain=args.deadline_drain,
                  video_encoder=args.video_encoder, hybrid_pacing=args.hybrid_pacing, smooth_deadlines=args.smooth_deadlines,
                  capacity_probe=args.capacity_probe, fast_release=args.fast_release, restore_peak=args.restore_peak, adaptive_pacing=args.adaptive_pacing,
                  delivery_aware=args.delivery_aware, delivery_log=args.delivery_log,
                  conditional_pacing=args.conditional_pacing,
                  keyframe_pacing=args.keyframe_pacing, pace_bursts=args.pace_bursts, emergency_cut=args.emergency_cut,
                  encoder_limit=args.encoder_limit, live_health=args.live_health, gradual_rejoin=args.gradual_rejoin, priority_retries=args.priority_retries,
                  hotspot_probes=args.hotspot_probes, second_chance=args.second_chance, adaptive_health=args.adaptive_health,
                  media_recovery=args.media_recovery, low_delay_retries=args.low_delay_retries,
                  confirmed_retries=args.confirmed_retries, early_failover=args.early_failover,
                  link_replay=args.link_replay, hybrid_keyframes=args.hybrid_keyframes,
                  paced_replay=args.paced_replay, capacity_replay=args.capacity_replay,
                  recovery_keyframes=args.recovery_keyframes, settled_keyframes=args.settled_keyframes,
                  keyframe_seconds=args.keyframe_seconds, resume_repair=args.resume_repair,
                  rapid_registration=args.rapid_registration,
                  retry_handshake=args.retry_handshake, adaptive_registration=args.adaptive_registration,
                  recover_group=args.recover_group, smart_reconnect=args.smart_reconnect, swift_reconnect=args.swift_reconnect,
                  expire_group=args.expire_group, expiry_schedule=args.expiries, expire_link=args.expire_link, drop_setup=args.drop_setup,
                  refresh_registration=args.refresh_registration, abr=args.abr, receiver=args.receiver, seconds=args.seconds, latency_ms=args.latency, seed=args.seed, mode=args.mode,
                  source_sha256=digest.hexdigest(), video_kbps=args.video_kbps, frame_paced=paced,
                  transport_modified=bool(subprocess.check_output(
                      ["git", "status", "--porcelain", "--", "Moblin/Media/Srtla", "Moblin/Media/HaishinKit/Srt"],
                      cwd=HERE.parents[1])),
                  receiver_library="Moblin Catalyst" if args.receiver.endswith("patched") else "Homebrew",
                  belabox_revision="37862da3d0c13b46956efd3f88877053293d97d6" if args.receiver.startswith("belabox") else None,
                  host_libsrt=subprocess.check_output(["pkg-config", "--modversion", "srt"], text=True).strip(),
                  harness_modified=bool(subprocess.check_output(
                      ["git", "status", "--porcelain", "--", "."], cwd=HERE)),
                  revision=subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=HERE, text=True).strip(),
                  rebind=args.rebind, results=results)
    if args.reference:
        report["reference"] = str(args.reference)
    else:
        report["audio_kbps"] = args.audio_kbps or 128
    lines = ["# Moblin SRTLA", "",
             f"{args.receiver}, {args.mode}, {args.seconds} s, {args.video_kbps} kbps video, {args.latency} ms, seed {args.seed}", ""]
    sources = credits(args.video, args.trace)
    if args.reference:
        previous = args.reference.with_name("report.json")
        if previous.is_file() and args.reference.name == "reference.mkv":
            original = json.loads(previous.read_text())
            if original.get("source_sha256") == report["source_sha256"]:
                sources.extend(row for row in original.get("sources", []) if row[0].startswith("Video excerpt"))
    if sources:
        report["sources"] = sources
        lines.extend(f"[{title}]({url}) · [License]({license_url})  " for title, url, license_url in sources)
        lines.append("")
    for scenario in scenarios:
        if paced:
            trace = args.trace or HERE / "routes" / f"{scenario}.csv"
            copy = args.out / f"{scenario}.csv"
            if trace.resolve() != copy.resolve():
                shutil.copyfile(trace, copy)
        if args.reconnect:
            with ExitStack() as stack:
                if args.swift_reconnect:
                    binary = args.reuse_build or HERE / ".build/release/Harness"
                    args.supervisor = stack.enter_context(supervisor(binary, args.out / "supervisor.log"))
                status = recover(args, profiles[scenario], report, lines, transport)
            record_media(args, report)
            return status
        try:
            result = run(args, scenario, profiles.get(scenario, {}), counts)
            drops = sum(link["lost"] + link["blackout"] + link["overflow"] + link["mtu"] for link in result["links"])
            detail = (f"{result['received']}/{result['sent']} delivered, {drops} dropped on wire, "
                      f"{result['retransmits']} retransmits, {result['p95_ms']:.1f} ms p95, "
                      f"{result['max_gap_ms']:.1f} ms max gap")
            if paced:
                detail += f", {result['playback']['video']['frames']} video frames decoded"
            failed = [k for k, v in result["checks"].items() if not v]
            if failed:
                detail += ", failed " + ", ".join(failed)
        except (OSError, ValueError, RuntimeError, subprocess.TimeoutExpired) as exc:
            detail = f"{exc} (see {scenario}/stream.log)"
            result = dict(scenario=scenario, error=detail, passed=False)
        results.append(result)
        lines.append(f"- {scenario} {'PASS' if result['passed'] else 'FAIL'} — {detail}")
        print(lines[-1], flush=True)
        if "quality" in result:
            quality = result["quality"]
            lines.append(f"  - {quality['active_av_pct']}% A/V with a picture under 200 ms old, "
                         f"{quality['intentional_skips']} skipped and {quality['lost_video_slots']} lost video slots")
            lines.append(f"  - {quality['usable_pct']}% usable A/V slots, {quality['longest_impaired_ms']} ms "
                         f"longest impairment. Luma SSIM for encoder {quality['encode']['ssim_y']}, "
                         f"transport {quality['wire']['ssim_y']}, end to end {quality['viewer']['ssim_y']}")
        if "audio" in result:
            sound = result["audio"]
            lines.append(f"  - Tone present in {sound['tone_pct']}% of 20 ms windows, "
                         f"{sound['quiet_ms']} ms quiet, longest gap {sound['longest_quiet_ms']} ms")
        if "bitrate" in result:
            rate = result["bitrate"]
            lines.append(f"  - {args.abr} requested {rate['min_kbps']}–{rate['max_kbps']} kbps, "
                         f"{rate['changes']} changes, {rate['ts_kbps']} kbps mean TS")
            lines.append(f"  - {rate['keyframe_requests']} recovery requests, {rate['keyframes']} encoded keyframes")
        if (args.paced_replay or args.capacity_replay or args.link_replay) and "paced_replay_stats" in result:
            replay = result["paced_replay_stats"]
            lines.append(f"  - Paced replay queued {replay['released']} of {replay['planned']} candidates, "
                         f"{replay['withheld']} withheld for capacity")
        if "rebind" in result:
            rebound = result["rebind"]
            lines.append(f"  - {rebound['recognized']}/{rebound['scheduled']} source rebinds answered by the receiver on the new path, "
                         f"slowest after {rebound['max_recognized_after_ms']} ms, {rebound['stale_packets']} receiver datagrams to retired paths")
        if "playback" in result:
            for link in result["links"]:
                lines.append(f"  - {link['name']} forwarded {link['forwarded']} media datagrams, "
                             f"{link['overflow']} queue drops, {link['max_queue_ms']} ms peak queue wait, "
                             f"{link['reverse_drops']} return drops, {link['restarts']} relay restarts")
            for event in result["recoveries"]:
                delay = "no traffic" if event["resumed_ms"] is None else f"{event['resumed_ms']} ms to first forward"
                lines.append(f"  - {event['link']} offline {event['down']}–{event['up']} s, {delay}")
            player = result["playback"]
            lines.append(f"  - Longest decoded timestamp gaps were {player['video']['max_missing_ms']} ms "
                         f"for video and {player['audio']['max_missing_ms']} ms for audio")
        (args.out / "report.json").write_text(json.dumps(report, indent=2) + "\n")
        (args.out / "summary.md").write_text("\n".join(lines) + "\n")
    record_media(args, report)
    print(args.out)
    return int(any("error" in r or (args.check and not r["passed"]) for r in results))


if __name__ == "__main__":
    sys.exit(main())
