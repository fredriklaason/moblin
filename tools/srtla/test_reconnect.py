import json
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

from radio import Sample, read_trace
from reconnect import Disconnect, blackouts, recover, sustained, verified_timeline


class RecoveryTests(unittest.TestCase):
    def test_dead_zone_is_intersection_of_all_uplink_outages(self):
        path = Path(__file__).parent / "routes/dead-zone.csv"
        self.assertEqual(blackouts(read_trace(path, 30)), [(5.37, 17.4)])

    def test_multiple_outages_and_atomic_handoff(self):
        def sample(second, rate):
            return Sample(second, "radio", rate, 10, 20, 2, 0, 0, 1, 80)
        profiles = {"a": [sample(0, 1), sample(2, 0), sample(5, 1), sample(9, 0)],
                    "b": [sample(0, 0), sample(2, 1), sample(3, 0)]}
        self.assertEqual(blackouts(profiles), [(3, 5), (9, None)])

    def test_stability_requires_fresh_source_and_continuous_delivery(self):
        frames = {i: 1 + i / 30 for i in range(90)}
        self.assertIsNone(sustained(frames, 1.1, 2))
        del frames[38]
        self.assertIsNone(sustained(frames, 1, 2))
        self.assertEqual(sustained(frames, 1, 3), frames[39])
        frames[67] += 0.25
        self.assertIsNone(sustained(frames, 1, 3))

    def test_timeline_counts_gaps_between_sessions_and_at_edges(self):
        frames = [{i: 0 for i in range(20, 50)}, {i: 0 for i in range(80, 110)}]
        self.assertEqual(verified_timeline(frames, 4), dict(verified_s=2, longest_unverified_s=1))
        self.assertEqual(verified_timeline([], 4), dict(verified_s=0, longest_unverified_s=4))

    def test_reconnect_keeps_clock_and_uses_next_source_position(self):
        with tempfile.TemporaryDirectory() as temp:
            args = SimpleNamespace(seconds=20, out=Path(temp), retry_delay=None, rebind=None)
            now = 100
            attempts = []

            def advance(seconds):
                nonlocal now
                now += seconds

            def transport(options, scenario, profiles, counts, folder):
                attempts.append((options.epoch, options.attempt_start, folder.name))
                if len(attempts) == 1:
                    advance(6)
                    raise Disconnect("connect timer expired")
                return dict(sent=12, received=12)

            ticks = {i: i / 30 + 1 for i in range(345, 600)}
            with patch("reconnect.time.monotonic", lambda: now), patch("reconnect.time.sleep", advance), \
                    patch("reconnect.measure", side_effect=[{}, ticks]):
                self.assertEqual(recover(args, {}, {}, [], transport), 0)
            self.assertEqual(attempts, [(100, 0, "attempt-1"), (100, 11, "attempt-2")])
            self.assertTrue(json.loads((args.out / "recovery.json").read_text())["recovered"])

    def test_a_failed_transport_is_not_retried_as_network_loss(self):
        with tempfile.TemporaryDirectory() as temp:
            args = SimpleNamespace(seconds=20, out=Path(temp), retry_delay=0, rebind=None)
            with patch("harness.transport", side_effect=RuntimeError("startup failed")) as transport:
                self.assertEqual(recover(args, {}, {}, [], transport), 1)
                transport.assert_called_once()
