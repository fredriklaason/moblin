import json
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

from radio import Sample, read_trace
from reconnect import (Disconnect, blackouts, describe_unrepaired, measure, media_interruptions, rebind_windows,
                       recover, sustained, unrepaired_packets, verified_timeline)


class RecoveryTests(unittest.TestCase):
    def test_keyframe_verification_separates_requests_video_and_audio(self):
        with tempfile.TemporaryDirectory() as temp:
            folder = Path(temp)
            (folder / "arrivals.csv").write_text("frame,uptime_ns\n0,1000000000\n2,1100000000\n")
            (folder / "bitrate.csv").write_text(
                "frame,ts_bytes,keyframe_requested,keyframe\n0,188,0,1\n1,188,1,0\n2,188,0,1\n")
            event = {}
            with patch("reconnect.pictures", side_effect=[{0: "a", 2: "b"}, {0: "x", 2: "b"}]), \
                    patch("reconnect.audible", return_value={0}):
                self.assertEqual(measure(folder, 0, event), {})
            self.assertEqual(event["keyframe_requests"], [1])
            self.assertEqual(event["keyframes"], [0, 2])
            self.assertEqual(event["verified_video_keyframes"], [2])

    def test_rebind_groups_simultaneous_and_overlapping_changes(self):
        changes = [dict(second=t, link=link) for t, link in [(3, "wifi"), (3, "a"), (3.4, "b"), (7, "a")]]
        frames = {i: i / 30 + 1 for i in range(120, 330)}
        a, b = rebind_windows([dict(rebind=changes)], [frames], 11)
        self.assertEqual(a["links"], ["wifi", "a", "b"])
        self.assertEqual(a["delay_s"], 1.6)
        self.assertEqual(b["delay_s"], 1)

    def test_later_success_does_not_hide_unrecovered_rebind(self):
        changes = [dict(second=t, link="a") for t in (3, 5)]
        frames = {i: i / 30 + 1 for i in range(140, 240)}
        a, b = rebind_windows([dict(rebind=changes)], [frames], 8)
        self.assertIsNone(a["av_s"])
        self.assertEqual(b["av_s"], 6)

    def test_rebind_requires_one_stable_session(self):
        frames = {i: i / 30 + 1 for i in range(90, 110)}
        resumed = {i: i / 30 + 1 for i in range(110, 125)}
        event, = rebind_windows([dict(rebind=[dict(second=3, link="a")]), {}], [frames, resumed], 5)
        self.assertIsNone(event["av_s"])

    def test_rebind_diagnosis_shows_run_cut_by_next_change(self):
        changes = [dict(second=t, link="a") for t in (3, 4.4)]
        frames = {i: i / 30 + 1 for i in range(110, 200)}
        first, _ = rebind_windows([dict(rebind=changes)], [frames], 8)
        self.assertIsNone(first["av_s"])
        self.assertEqual(first["folder"], "attempt-1")
        self.assertEqual(first["diagnosis"], dict(
            window_s=1.4, window_frames=42, latest_start_frame=102, first_useful_s=frames[110], first_useful_frame=110,
            unbounded_av_s=frames[110], best_run=dict(first_frame=110, last_frame=131, frames=22, first_s=frames[110]),
            cause="window ended"))

    def test_rebind_diagnosis_separates_broken_runs_from_no_frames(self):
        frames = {i: i / 30 + 1 for i in [*range(95, 115), *range(120, 130)]}
        broken, = rebind_windows([dict(folder="attempt-1", rebind=[dict(second=3, link="a")])], [frames], 5)
        self.assertEqual(broken["diagnosis"]["cause"], "run broken")
        self.assertEqual(broken["diagnosis"]["best_run"]["frames"], 20)
        self.assertIsNone(broken["diagnosis"]["unbounded_av_s"])
        empty, = rebind_windows([dict(folder="attempt-1", rebind=[dict(second=3, link="a")])], [{}], 5)
        self.assertEqual(empty["diagnosis"]["cause"], "no verified frames")
        self.assertIsNone(empty["diagnosis"]["first_useful_s"])

    def test_unrepaired_packets_flag_retransmits_onto_changing_paths(self):
        with tempfile.TemporaryDirectory() as temp:
            folder = Path(temp)
            (folder / "missing.csv").write_text("first,last\n1,3\n")
            (folder / "packets.csv").write_text(
                "second,link,event,first,last,drop\n"
                "8.8,a,send,1,2,blackout\n9.17,b,retry,1,1,\n9.4,b,retry,2,2,\n"
                "9.0,a,send,3,3,blackout\n2.0,a,send,4,4,blackout\n")
            path = dict(link="b", opened_s=None, retired_s=9.3, recognized_s=0.2)
            fresh = dict(link="b", opened_s=9.3, retired_s=None, recognized_s=9.7)
            (folder / "rebind.json").write_text(json.dumps(dict(paths=[path, fresh])))
            packets = unrepaired_packets(folder, 7, 10)
        self.assertEqual([p["seq"] for p in packets], [1, 2, 3])
        self.assertEqual(packets[0]["retries"],
                         [dict(s=9.17, link="b", drop=None, unrecognized=False, before_change_s=0.13)])
        self.assertEqual(packets[1]["retries"],
                         [dict(s=9.4, link="b", drop=None, unrecognized=True, before_change_s=None)])
        self.assertEqual(packets[2]["retries"], [])
        self.assertEqual(describe_unrepaired(packets),
                         "3 unrepaired packets first sent 8.8–9.0 s (a blackout 3). 1 never retransmitted, 2 last "
                         "retransmitted onto a path that was unrecognized or changed address within 0.5 s.")

    def test_media_damage_excludes_startup_and_bridges_isolated_good_frames(self):
        frames = dict.fromkeys([*range(35, 40), 45, *range(60, 90)])
        episodes = media_interruptions([frames], 35, 4)
        self.assertEqual(episodes, [
            dict(start_frame=40, end_frame=60, span_s=0.667, missing_frames=19),
            dict(start_frame=90, end_frame=120, span_s=1, missing_frames=30),
        ])
        self.assertEqual(media_interruptions([{}], 0, 4)[0]["missing_frames"], 120)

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
