import bisect
import hashlib
import itertools
import math
import os
import random
import tempfile
import unittest
from collections import deque
from dataclasses import replace
from pathlib import Path

from fuzz import FAULTS, OVERLAP_FAULTS, generate
from harness import record_forward, recoveries
from radio import Direction, FaultSample, read_trace


class FaultTests(unittest.TestCase):
    base = FaultSample(0, "wifi", 10, 4, 20, 0, 0, 0, 1, 64)

    def test_late_packet_only_recovers_its_own_window(self):
        trace = read_trace(Path(__file__).parent / "routes/flap.csv", 14)
        events = recoveries(trace)
        pending = deque(events)
        record_forward(pending, 2.9, 5.16)
        record_forward(pending, 5.17, 5.20)
        record_forward(pending, 8.01, 8.05)
        self.assertEqual([r["resumed_ms"] for r in events], [None, None, 50])

    def test_mtu_silently_drops_data_but_passes_small_packets(self):
        path = Direction([replace(self.base, mtu=1280)], True, 1)
        self.assertEqual(path.send(0, 1360)[0], "mtu")
        self.assertIsNone(path.send(0, 80)[0])

    def test_stalled_uplink_releases_a_burst_and_feedback_is_unaffected(self):
        sample = replace(self.base, release=0.8, duplicate_pct=100)
        up = Direction([sample], True, 1)
        down = Direction([sample], False, 1)
        for t in (0.1, 0.2, 0.3):
            self.assertAlmostEqual(t + up.send(t, 1000)[1], 0.8)
            self.assertTrue(up.held and up.duplicate)
            self.assertLess(down.send(t, 100)[1], 0.02)
            self.assertFalse(down.duplicate or down.held)

    def test_replayable_schedules(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "trace.csv"
            for seed in range(100):
                links = 2 + seed % 2
                seconds = (24, 60, 120)[seed % 3]
                generate(path, seconds, seed, links)
                first = path.read_bytes()
                routes = read_trace(path, seconds)
                self.assertEqual(len(routes), links)
                self.assertEqual({s.fault for group in routes.values() for s in group}, {*FAULTS, "healthy"})
                for group in routes.values():
                    self.assertTrue(group[-1].up_mbps and group[-1].down_mbps)
                    self.assertLessEqual(group[-1].second, seconds - 5)
                    up = Direction(group, True, seed)
                    rng = random.Random(seed)
                    for sample in group:
                        reason, delay, queue = up.send(sample.second, rng.randint(40, 1360))
                        self.assertGreaterEqual(delay, 0)
                        self.assertGreaterEqual(queue, 0)
                        self.assertIn(reason, (None, "lost", "blackout", "overflow", "mtu"))
                generate(path, seconds, seed, links)
                self.assertEqual(first, path.read_bytes())


    def test_packet_trains(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "trace.csv"
            seeds = range(int(os.environ.get("SRTLA_FUZZ_SEEDS", "10")))
            for seed, overlap in itertools.product(seeds, (False, True)):
                rng = random.Random(seed)
                links = rng.choice([2, 3])
                seconds = rng.randint(24, 90)
                generate(path, seconds, seed, links, overlap)
                for name, rows in read_trace(path, seconds).items():
                    for upstream in (False, True):
                        with self.subTest(seed=seed, overlap=overlap, link=name, upstream=upstream):
                            model = Direction(rows, upstream, f"{seed}/{name}/{upstream}")
                            t = 0
                            while t < seconds:
                                size = rng.choice([60, 80, 224, 1360, 1360, rng.randint(44, 1500)])
                                reason, delay, queue = model.send(t, size)
                                self.assertTrue(math.isfinite(delay + queue))
                                self.assertGreaterEqual(min(delay, queue, model.queued), 0)
                                self.assertIn(reason, (None, "lost", "overflow", "blackout", "mtu"))
                                if reason:
                                    self.assertFalse(model.duplicate or model.held)
                                t += rng.expovariate(25 if upstream else 8)
                            self.assertIn(model.send(seconds + 5, 64)[0], (None, "lost"))


def state(rows, t):
    return rows[bisect.bisect_right([r.second for r in rows], t) - 1]


def episodes(routes):
    spans = []
    for name, rows in routes.items():
        impaired = []
        for row in rows:
            if row.fault == "healthy" and impaired:
                core = [r for r in impaired if r.fault != "recovery"][-1].second
                recovery = next(r.second for r in impaired if r.fault == "recovery")
                spans.append((impaired[0].second, row.second, name, impaired[0].fault, core, recovery))
                impaired = []
            elif row.fault != "healthy":
                impaired.append(row)
    return sorted(spans)


def incidents(routes):
    groups = []
    for span in episodes(routes):
        if groups and span[0] < max(s[1] for s in groups[-1]):
            groups[-1].append(span)
        else:
            groups.append([span])
    return groups


class JourneyTests(unittest.TestCase):
    def test_journeys_replay_staggered_outages_and_return_to_ten(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "journey.csv"
            schedules = set()
            for links, seed in itertools.product((2, 3), range(32)):
                with self.subTest(links=links, seed=seed):
                    generate(path, 24, seed, links, journey=True)
                    routes = read_trace(path, 24)
                    self.assertEqual(len(routes), links)
                    initial = path.read_bytes()
                    generate(path, 24, seed, links, journey=True)
                    self.assertEqual(initial, path.read_bytes())
                    groups = list(zip(*routes.values(), strict=True))
                    rates = [sum(round(r.up_mbps * 1000) for r in rows) for rows in groups]
                    self.assertEqual(len(rates), 48)
                    self.assertEqual((rates[0], min(rates), max(rates), rates[-1]), (10000, 0, 10000, 10000))
                    self.assertTrue(any(0 < rate < 1500 for rate in rates))
                    last_blackout = max(i for i, rate in enumerate(rates) if rate == 0)
                    returns = [next(i for i, row in enumerate(rows) if i > last_blackout and row.up_mbps)
                               for rows in routes.values()]
                    self.assertEqual(len(set(returns)), links)
                    self.assertTrue(all(rate == 10000 for rate in rates[-10:]))
                    schedules.add(tuple(returns))
            self.assertGreater(len(schedules), 12)

    def test_journey_and_overlap_are_exclusive(self):
        with self.assertRaisesRegex(ValueError, "either overlap or journey"):
            generate(None, 24, 1, 2, overlap=True, journey=True)


class OverlapTests(unittest.TestCase):
    def trace(self, temp, seconds, seed, links):
        path = Path(temp) / f"{seconds}-{seed}-{links}.csv"
        generate(path, seconds, seed, links, overlap=True)
        return path, read_trace(path, seconds)

    def test_default_schedules_are_unchanged(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "trace.csv"
            for seed, links, digest in [
                    (601, 3, "dac04c55eecf259d8fd555b07f45e35a4f309e3f6b210557ebd7dd32f167591a"),
                    (19, 2, "3de6a18dd42a77a0eb99d0cbf88775b849cd9bdfb2ce0e80a1fae6473535d795")]:
                generate(path, 90, seed, links)
                self.assertEqual(hashlib.sha256(path.read_bytes()).hexdigest(), digest)

    def test_replayable_valid_and_recovered(self):
        with tempfile.TemporaryDirectory() as temp:
            for seed in range(60):
                links = 2 + seed % 2
                seconds = (24, 60, 300)[seed % 3]
                with self.subTest(seed=seed, links=links, seconds=seconds):
                    path, routes = self.trace(temp, seconds, seed, links)
                    first = path.read_bytes()
                    expected = set(OVERLAP_FAULTS) - ({"overload-ack"} if links == 3 else set())
                    self.assertEqual(len(routes), links)
                    faults = {s.fault for group in routes.values() for s in group}
                    self.assertEqual(faults, expected | {"healthy"})
                    for group in routes.values():
                        self.assertEqual(group[-1].fault, "healthy")
                        self.assertTrue(group[-1].up_mbps and group[-1].down_mbps)
                        self.assertLessEqual(group[-1].second, seconds - 5)
                    self.assertTrue(all(event["up"] > event["down"] for event in recoveries(routes)))
                    self.trace(temp, seconds, seed, links)
                    self.assertEqual(first, path.read_bytes())

    def test_wifi_loss_overload_and_ack_blackout_at_once(self):
        with tempfile.TemporaryDirectory() as temp:
            for seed in range(40):
                for links in (2, 3):
                    with self.subTest(seed=seed, links=links):
                        _, routes = self.trace(temp, 24 + seed, seed, links)
                        moments = sorted({r.second for rows in routes.values() for r in rows})
                        found = False
                        for t in moments:
                            now = {name: state(rows, t) for name, rows in routes.items()}
                            wifi = now["wifi"].fault == "wifi-loss" and not now["wifi"].up_mbps
                            cells = [s for name, s in now.items() if name != "wifi"]
                            overload = any(s.fault.startswith("overload") and s.rtt_ms > 120 for s in cells)
                            ack = any(not s.down_mbps and s.up_mbps for s in cells)
                            found |= wifi and overload and ack
                        self.assertTrue(found)

    def test_simultaneous_staggered_and_rolling_failures_on_different_links(self):
        with tempfile.TemporaryDirectory() as temp:
            for seed in range(20):
                for links in (2, 3):
                    with self.subTest(seed=seed, links=links):
                        _, routes = self.trace(temp, 120, seed, links)
                        groups = incidents(routes)
                        self.assertGreaterEqual(len(groups), 5)
                        kinds = set()
                        for group in groups:
                            self.assertGreaterEqual(len(group), 2)
                            self.assertEqual(len({span[2] for span in group}), len(group))
                            cores = sorted((span[4], span[5]) for span in group)
                            spread = (cores[-1][0] - cores[0][0]) / (max(s[1] for s in group) - group[0][0])
                            together = max(c[0] for c in cores) < min(c[1] for c in cores)
                            if spread < 0.03 and together:
                                kinds.add("simultaneous")
                            elif together and spread > 0.08:
                                kinds.add("staggered")
                            if together and cores[0][1] - cores[1][0] < 0.12 * (cores[-1][1] - cores[0][0]):
                                kinds.add("rolling")
                        self.assertLessEqual({"simultaneous", "staggered", "rolling"}, kinds)

    def test_durations_and_severities_vary(self):
        with tempfile.TemporaryDirectory() as temp:
            _, routes = self.trace(temp, 600, 5, 3)
            blackouts = [span[5] - span[4] for span in episodes(routes) if span[3] == "wifi-loss"]
            self.assertGreater(max(blackouts), 2.5 * min(blackouts))
            rtts = {r.rtt_ms for rows in routes.values() for r in rows if r.fault == "overload"}
            self.assertGreater(max(rtts) - min(rtts), 200)
            rates = {r.up_mbps for r in routes["wifi"] if r.fault == "wifi-loss" and r.up_mbps}
            self.assertGreater(len(rates), 10)

    def test_rejects_invalid_ranges(self):
        with tempfile.TemporaryDirectory() as temp:
            for seconds, links in [(23, 3), (28801, 2), (60, 4)]:
                with self.assertRaises(ValueError):
                    generate(Path(temp) / "trace.csv", seconds, 1, links, overlap=True)
