import csv
import os
import selectors
import subprocess
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager


class LiveHealth:
    def __init__(self):
        self.pts = {}
        self.last = {}
        self.first = None
        self.corrupt = None
        self.still = 0
        self.motion = False
        self.quiet = 0
        self.loud = False
        self.audio_until = 0

    def observe(self, now, kind, pts, duration, value, flags):
        if self.first is None:
            self.first = now
        if kind == "error":
            if value == 1:
                self.corrupt = max(self.corrupt or -1, pts)
            else:
                self.audio_until = now + 40_000_000
            return
        previous = self.pts.get(kind)
        self.last[kind] = now
        if pts >= 0:
            self.pts[kind] = pts + (duration if duration > 0 else 33333 if kind == "video" else 0)
        if kind == "video":
            if flags & 2:
                self.corrupt = max(self.corrupt or -1, pts)
            elif flags & 1:
                if self.corrupt is None or pts > self.corrupt:
                    self.corrupt = None
            elif previous is not None and pts > previous + 16_666:
                self.corrupt = max(self.corrupt or -1, pts)
            if value >= 1.5:
                self.motion = True
            if self.motion and 0 <= value <= 0.05:
                self.still += 1
            else:
                self.still = 0
        elif kind == "audio":
            if flags & 2 or (previous is not None and pts > previous + 5000):
                self.audio_until = now + 40_000_000
            if 0 <= value <= 8 and self.loud:
                self.quiet += duration
            else:
                self.quiet = 0
                self.loud = value >= 200
        else:
            raise ValueError(f"Unknown decoder event {kind}")

    def state(self, now):
        if self.first is None:
            return "waiting"
        reasons = []
        for kind in ("video", "audio"):
            if now - self.last.get(kind, self.first) >= 200_000_000:
                reasons.append(kind + "-stall")
        if self.corrupt is not None:
            reasons.append("corrupt")
        if self.still >= 4:
            reasons.append("freeze")
        if self.quiet >= 40000:
            reasons.append("silence")
        if now < self.audio_until:
            reasons.append("audio-error")
        return "+".join(reasons) or "clear"


def follow(folder, decoder, done):
    source = folder / "received.ts"
    health = LiveHealth()
    previous = "waiting"
    deadline = None
    pending = b""
    buffer = b""
    with (folder / "live-health.csv").open("w", newline="", buffering=1) as output, \
            (folder / "live-decoder.log").open("wb") as errors, selectors.DefaultSelector() as selector, \
            subprocess.Popen([decoder], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=errors, bufsize=0) as proc:
        writer = csv.writer(output)
        writer.writerow(["uptime_ns", "kind", "pts_us", "duration_us", "value", "flags", "state"])
        try:
            selector.register(proc.stdout, selectors.EVENT_READ)
            os.set_blocking(proc.stdin.fileno(), False)
            while not source.exists():
                if done.wait(0.005):
                    if not source.exists():
                        return
                    break
            with source.open("rb", buffering=0) as capture:
                while True:
                    if done.is_set():
                        if deadline is None:
                            deadline = time.monotonic() + 5
                        elif time.monotonic() > deadline:
                            raise TimeoutError("Live decoder failed to drain")
                    if not proc.stdin.closed:
                        finished = done.is_set()
                        if not pending:
                            pending = capture.read(65536)
                        if pending:
                            sent = proc.stdin.write(pending)
                            if sent:
                                pending = pending[sent:]
                        elif finished:
                            if not capture.tell():
                                return
                            proc.stdin.close()
                    if selector.select(0.001 if pending else 0.005):
                        chunk = proc.stdout.read(65536)
                        if not chunk:
                            if not proc.stdin.closed or buffer or proc.wait(timeout=2):
                                raise RuntimeError("Decoder stopped unexpectedly, see live-decoder.log")
                            break
                        *lines, buffer = (buffer + chunk).split(b"\n")
                        for line in lines:
                            kind, pts, duration, value, flags = line.decode().split(",")
                            now = time.monotonic_ns()
                            health.observe(now, kind, int(pts), int(duration), float(value), int(flags))
                            previous = health.state(now)
                            writer.writerow([now, kind, pts, duration, value, flags, previous])
                    now = time.monotonic_ns()
                    state = health.state(now)
                    if state != previous:
                        writer.writerow([now, "clock", -1, 0, 0, 0, state])
                        previous = state
        finally:
            if proc.poll() is None:
                proc.kill()


@contextmanager
def monitor(folder, decoder):
    done = threading.Event()
    with ThreadPoolExecutor(1) as worker:
        task = worker.submit(follow, folder, decoder, done)
        try:
            yield
        except BaseException:
            done.set()
            raise
        done.set()
        task.result()


def sample_alerts(events, first_ns, frames):
    iterator = iter(events)
    row = next(iterator, None)
    state = "waiting"
    for offset in range(frames):
        deadline = first_ns + offset * 1_000_000_000 // 30
        while row and int(row["uptime_ns"]) <= deadline:
            state = row["state"]
            row = next(iterator, None)
        yield state


def score_live(folder, attempt):
    with (folder / "arrivals.csv").open() as source:
        first_ns = int(next(csv.DictReader(source))["uptime_ns"])
    with (folder / "live-health.csv").open() as source:
        events = list(csv.DictReader(source))
    first = attempt["first_frame"]
    end = attempt["first_encoded_frame"] + attempt["encoded_frames"]
    verified = {i for start, stop in attempt["verified_ranges"] for i in range(start, stop)}
    states = sample_alerts(events, first_ns, end - first)
    marked = set()
    waiting = 0
    for i, state in enumerate(states, first):
        if state == "waiting":
            waiting += 1
        elif state != "clear":
            marked.add(i)
    damage = set(range(first, end)) - verified
    videos = [row for row in events if row["kind"] == "video" and int(row["pts_us"]) >= 0]
    delays = sorted((int(row["uptime_ns"]) - first_ns) / 1e6 -
                    (round(int(row["pts_us"]) * 30 / 1e6) - 30 - first) * 1000 / 30 for row in videos)
    return dict(frames=end - first, waiting=waiting, damage=len(damage), detected=len(damage & marked),
                missed=len(damage - marked), false_alarms=len(verified & marked), video=len(videos),
                audio=sum(row["kind"] == "audio" for row in events),
                stall_events=sum(row["kind"] == "clock" and "stall" in row["state"] for row in events),
                median_video_ms=round(delays[len(delays) // 2], 2) if delays else None)
