import math
import os
import random
import tempfile
import unittest
from collections import deque
from dataclasses import replace
from pathlib import Path

from fuzz import FAULTS, generate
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
            for seed in range(int(os.environ.get("SRTLA_FUZZ_SEEDS", "10"))):
                rng = random.Random(seed)
                links = rng.choice([2, 3])
                seconds = rng.randint(24, 90)
                generate(path, seconds, seed, links)
                for name, rows in read_trace(path, seconds).items():
                    for upstream in (False, True):
                        with self.subTest(seed=seed, link=name, upstream=upstream):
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
