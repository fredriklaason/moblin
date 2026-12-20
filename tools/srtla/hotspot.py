import csv
import heapq
from itertools import count

from radio import Direction, Tether


class HotspotMonitor:
    def __init__(self, tether, seed, output, start):
        wifi, cell = tether.hops
        self.stages = {(rows[0].link, up): Direction(rows, up, f"probe/{seed}/{rows[0].link}/{up}")
                       for rows in tether.hops for up in (True, False)}
        local, upstream = wifi[0].link, cell[0].link
        self.route = [(local, True), (upstream, True), (upstream, False), (local, False)]
        self.first = {self.route[0], self.route[2]}
        self.routes = [self.route[::3], self.route]
        self.pending = []
        self.serial = count()
        self.latest = [None, None]
        self.start = start
        self.local_since = None
        self.schedule(start, self.tick, 0)
        self.log = csv.writer(output)
        self.log.writerow(["second", "wifi", "upstream", "local_rtt_ms", "remote_rtt_ms",
                           "local_age_ms", "remote_age_ms"])

    def schedule(self, at, action, *args):
        heapq.heappush(self.pending, (at, next(self.serial), action, args))

    def advance(self, now):
        while self.pending and self.pending[0][0] <= now:
            at, _, action, args = heapq.heappop(self.pending)
            action(at, *args)

    def packet(self, at, stage, size):
        if stage in self.first:
            self.advance(at)
        self.schedule(at, self.stages[stage].send, size)

    def probe(self, at, sent, route, index):
        if index == len(self.routes[route]):
            previous = self.latest[route]
            if previous is None or sent > previous[0]:
                self.latest[route] = (sent, at)
            return
        stage = self.stages[self.routes[route][index]]
        reason, delay, _ = stage.send(at, 64)
        if not reason:
            self.schedule(at + delay, self.probe, sent, route, index + 1)

    def tick(self, now, step):
        self.schedule(self.start + (step + 1) / 10, self.tick, step + 1)
        for route in range(2):
            self.probe(now, now, route, 0)
        local, remote = self.latest
        wifi = self.status(now, local, 0.3, 0.045)
        upstream = "unknown"
        if wifi == "healthy":
            if self.local_since is None:
                self.local_since = local[0]
            if remote and remote[0] >= self.local_since:
                upstream = self.status(now, remote, 0.45, 0.15 + local[1] - local[0])
            elif now - self.local_since >= 0.45:
                upstream = "down"
        else:
            self.local_since = None
        rtts = [round(1000 * (x[1] - x[0]), 1) if x else "" for x in self.latest]
        ages = [round(1000 * (now - x[0]), 1) if x else "" for x in self.latest]
        self.log.writerow([round(now, 4), wifi, upstream, *rtts, *ages])

    def status(self, now, reply, timeout, slow):
        if reply is None:
            return "down" if now - self.start >= timeout else "unknown"
        sent, received = reply
        if round(now - sent, 6) >= timeout:
            return "down"
        return "slow" if received - sent >= slow else "healthy"


def replay(folder, profiles, seed, start, end):
    for index, (name, samples) in enumerate(profiles.items(), 1):
        if not isinstance(samples, Tether):
            continue
        with (folder / f"hotspot-{index}.csv").open("w", newline="") as output, (folder / "hops.csv").open() as source:
            monitor = HotspotMonitor(samples, f"{seed}/{name}", output, start)
            for row in csv.DictReader(source):
                stage = (row["hop"], row["direction"] == "up")
                at = float(row["second"])
                if stage in monitor.stages and at < end:
                    monitor.packet(at, stage, int(row["bytes"]))
            monitor.advance(end)
