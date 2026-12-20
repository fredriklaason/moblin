import bisect
import csv
import math
import random
from collections import deque
from dataclasses import dataclass


@dataclass(frozen=True)
class Sample:
    second: float
    link: str
    up_mbps: float
    down_mbps: float
    rtt_ms: float
    jitter_ms: float
    loss_pct: float
    return_loss_pct: float
    burst: float
    queue_kb: float


@dataclass(frozen=True)
class FaultSample(Sample):
    mtu: float = 0
    release: float = 0
    duplicate_pct: float = 0
    fault: str = "healthy"


def read_trace(path, seconds):
    profiles = {}
    with path.open(newline="") as file:
        reader = csv.reader(file)
        header = next(reader, [])
        extended = header == [*Sample.__annotations__, *FaultSample.__annotations__]
        if not extended and header != list(Sample.__annotations__):
            raise ValueError(f"{path}: expected columns {', '.join(Sample.__annotations__)}")
        for line, row in enumerate(reader, 2):
            if len(row) != len(header) or not row[1].strip():
                raise ValueError(f"{path}:{line}: incomplete sample")
            numbers = [float(x) for x in row[:1] + (row[2:-1] if extended else row[2:])]
            if extended:
                sample = FaultSample(numbers[0], row[1], *numbers[1:], row[-1])
                if sample.duplicate_pct > 100 or sample.release > min(sample.second + 3, seconds):
                    raise ValueError(f"{path}:{line}: invalid fault parameters")
            else:
                sample = Sample(numbers[0], row[1], *numbers[1:])
            previous = profiles.setdefault(sample.link, [])
            if (not all(math.isfinite(x) and x >= 0 for x in numbers)
                    or max(sample.loss_pct, sample.return_loss_pct) > 100 or sample.burst < 1
                    or (max(sample.up_mbps, sample.down_mbps) and sample.queue_kb < 1.36)
                    or (not previous and sample.second != 0)
                    or (previous and sample.second <= previous[-1].second)):
                raise ValueError(f"{path}:{line}: invalid sample or timestamp")
            previous.append(sample)
    for key in list(profiles):
        if not key.endswith(".wifi"):
            continue
        name = key[:-5]
        if extended or not name or name.endswith(".wifi") or name not in profiles:
            raise ValueError(f"{path}: {key} needs a matching cellular link and standard samples")
        profiles[name] = Tether(profiles.pop(key), profiles[name])
    if len(profiles) not in (2, 3):
        raise ValueError("A trace needs two or three distinct links")
    if any(rows[-1].second >= seconds for rows in profiles.values()):
        raise ValueError(f"Trace exceeds {seconds} seconds. Increase --seconds to include recovery")
    return profiles


class Tether(list):
    def __init__(self, wifi, cellular):
        super().__init__()
        self.hops = wifi, cellular
        a, b = wifi[0], cellular[0]
        events = {s.second: s for s in wifi}
        radio = {s.second: s for s in cellular}
        for t in sorted(events.keys() | radio.keys()):
            a, b = events.get(t, a), radio.get(t, b)
            self.append(Sample(t, b.link, min(a.up_mbps, b.up_mbps), min(a.down_mbps, b.down_mbps),
                               a.rtt_ms + b.rtt_ms, math.hypot(a.jitter_ms, b.jitter_ms),
                               0, 0, 1, min(a.queue_kb, b.queue_kb)))


class TetherDirection:
    def __init__(self, samples, upstream, seed, log=None):
        self.samples = samples
        hops = samples.hops if upstream else reversed(samples.hops)
        self.stages = [Direction(rows, upstream, f"{seed}/{rows[0].link}") for rows in hops]
        self.handoff = 0
        self.held = self.duplicate = False
        self.log = log

    def send(self, t, size):
        arrival = t
        queued = 0
        for index, stage in enumerate(self.stages):
            drop, delay, wait = stage.send(arrival, size)
            if self.log:
                self.log.writerow([round(arrival, 6), stage.samples[0].link, "up" if stage.upstream else "down",
                                   size, round(1000 * wait, 3), drop])
            queued += wait
            if drop:
                return drop, 0, queued
            arrival += delay
            if index == 0:
                self.handoff = max(self.handoff, arrival)
                queued += self.handoff - arrival
                arrival = self.handoff
        return None, arrival - t, queued


class Direction:
    def __init__(self, samples, upstream, seed):
        self.samples = samples
        self.times = [s.second for s in samples]
        self.upstream = upstream
        self.rng = random.Random(seed)
        self.copies = random.Random(f"copies/{seed}")
        self.duplicate = False
        self.held = False
        self.pending = deque()
        self.queued = 0
        self.bad = False
        self.jitter = 0
        self.last = None

    def send(self, t, size):
        index = bisect.bisect_right(self.times, t) - 1
        sample = self.samples[index]
        self.duplicate = False
        self.held = False
        if isinstance(sample, FaultSample) and sample.mtu and size > sample.mtu:
            return "mtu", 0, 0
        while self.pending and self.pending[0][0] <= t:
            self.queued -= self.pending.popleft()[1]
        if not (sample.up_mbps if self.upstream else sample.down_mbps):
            return "blackout", 0, 0
        if self.queued + size > sample.queue_kb * 1000:
            return "overflow", 0, 0
        start = self.pending[-1][0] if self.pending else t
        finish = start
        remaining = size * 8
        phase = bisect.bisect_right(self.times, start) - 1
        while remaining > 0:
            link = self.samples[phase]
            rate = (link.up_mbps if self.upstream else link.down_mbps) * 1e6
            if not rate:
                return "blackout", 0, start - t
            end = self.times[phase + 1] if phase + 1 < len(self.times) else math.inf
            if finish + remaining / rate <= end:
                finish += remaining / rate
                break
            remaining -= (end - finish) * rate
            finish = end
            phase += 1
        self.pending.append((finish, size))
        self.queued += size
        probability = (sample.loss_pct if self.upstream else sample.return_loss_pct) / 100
        persistence = 1 - 1 / sample.burst
        self.bad = probability == 1 or (probability > 0 and self.rng.random() <
                                        (persistence * self.bad + (1 - persistence) * probability))
        if self.bad:
            return "lost", 0, start - t
        correlation = math.exp(-(finish - self.last) / 0.06) if self.last is not None else 0
        self.last = finish
        self.jitter = correlation * self.jitter + math.sqrt(1 - correlation ** 2) * self.rng.gauss(0, 1)
        propagation = max(0.1, sample.rtt_ms / 2 + self.jitter * sample.jitter_ms)
        arrival = finish + propagation / 1000
        if isinstance(sample, FaultSample) and self.upstream:
            self.duplicate = sample.duplicate_pct > 0 and self.copies.random() < sample.duplicate_pct / 100
            if sample.release > arrival:
                arrival = sample.release
                self.held = True
        return None, arrival - t, start - t


def roam(path, seconds, seed, count):
    rng = random.Random(seed)
    names = ["wifi", "5g-a", "5g-b"][:count]
    levels = [1.0] * count
    down = [0] * count
    until = 0
    with path.open("w", newline="") as file:
        writer = csv.writer(file)
        writer.writerow(Sample.__annotations__)
        for t in range(seconds):
            moving = 3 <= t < seconds - 7
            if moving and t >= until and (t == 8 or rng.random() < 0.06):
                until = t + rng.randint(2, 6)
            common = 0.25 if moving and t < until else 1.0
            for i, name in enumerate(names):
                if moving:
                    levels[i] = min(1.0, max(0.08, levels[i] + rng.gauss(0, 0.22)))
                    if t >= down[i] and (t == 5 and i == 0 or rng.random() < 0.09):
                        down[i] = t + rng.randint(1, 4)
                    if all(end > t for end in down):
                        down[i] = t
                else:
                    levels[i] = 1.0
                q = levels[i] * common
                if moving and t < down[i]:
                    writer.writerow([t, name, 0, 0, 0, 0, 0, 0, 1, 0])
                    continue
                up = (16, 10, 7)[i] * q ** 1.5
                rtt = (16, 36, 54)[i] + 150 * (1 - q) ** 2
                loss = 0.05 + 6 * (1 - q) ** 3
                writer.writerow([t, name, round(up, 3), round(3 * up, 3), round(rtt, 2),
                                 round(rtt * 0.13, 2), round(loss, 2), round(loss / 3, 2),
                                 round(1 + 4 * (1 - q), 2), (64, 80, 96)[i]])
