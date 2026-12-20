import json
import tempfile
import unittest
from pathlib import Path

from compare_recovery import compare
from switcher import aggregate, match_runs, recovery_switches, second_bins, simulate


class SwitchTests(unittest.TestCase):
    def test_recovery_switching_requires_three_complete_return_seconds(self):
        sizes = [100000, 99999, 250000, 249999, 250000, 250000, 250000, 250000, 0]
        result = recovery_switches(sizes, 8, 41, set(range(41, 101)) | {101, 251})
        policy = result["policies"][-1]
        self.assertEqual(policy["events"], [(2, "clips", 799.992), (7, "live", 2000)])
        self.assertEqual(policy["clips_s"], 5)
        self.assertEqual(policy["verified_live_frames"], 61)
        self.assertEqual(policy["unverified_live_frames"], 29)
        self.assertEqual(policy["below_s"], 1)
        self.assertEqual(result["policies"][0]["clips_s"], 3)

    def test_recovery_switching_counts_silence_after_delivery_stops(self):
        policy = recovery_switches([250000], 5, 0, {})["policies"][-1]
        self.assertEqual(policy["below_s"], 4)
        self.assertEqual(policy["clips_s"], 3)

    def test_guard_detects_high_bitrate_damage_and_waits_for_clean_return(self):
        clean = set(range(7, 37)) | set(range(52, 127))
        result = recovery_switches([500000] * 4, 4, 7, clean)
        self.assertEqual(result["policies"][-1]["clips_s"], 0)
        self.assertEqual(result["media_guard"], dict(
            verified_live_frames=75, unverified_live_frames=9, additional_clip_frames=36,
            high_rate_bad_frames=15, events=[(39, "hide"), (75, "clear")]))

    def test_guard_respects_existing_clips_and_ignores_short_damage(self):
        clean = set(range(8, 30))
        result = recovery_switches([0, 0, 0], 3, 0, clean)
        guard = result["media_guard"]
        self.assertEqual(result["policies"][-1]["clips_s"], 2)
        self.assertEqual(guard["events"], [(39, "hide")])
        self.assertEqual(guard["additional_clip_frames"], 0)
        self.assertEqual(guard["high_rate_bad_frames"], 0)
        self.assertEqual(guard["unverified_live_frames"], 8)

    def test_delivery_is_counted_in_decimal_kbps_and_silence_is_zero(self):
        scores = [dict(transport_ssim_y="1", viewer_ssim_y="0.75")] * 90
        slots = set(range(60))
        bins = second_bins([100000, 250000], scores, slots, slots)
        self.assertEqual(bins, [(800, 30, 0.75), (2000, 30, 0.75), (0, 0, 0.75)])

    def test_receiver_tail_does_not_extend_live_time(self):
        scores = [dict(transport_ssim_y="1", viewer_ssim_y="0.75")] * 30
        slots = set(range(30))
        bins = second_bins([100000, 4000], scores, slots, slots)
        self.assertEqual(bins, [(800, 30, 0.75)])

    def test_completed_second_drives_next_state(self):
        bins = [(800, 30, 0.9), (799, 12, 0.5), (500, 0, 0), (800, 30, 0.8), (900, 30, 1)]
        stats, events = simulate(bins, 800, 1, 1, 0)
        self.assertEqual(events, [(2, "clips", 799), (4, "live", 800)])
        self.assertEqual(stats["live_s"], 3)
        self.assertEqual(stats["clips_s"], 2)
        self.assertEqual(stats["active_live_s"], 2.4)
        self.assertEqual(stats["impaired_live_s"], 0.6)
        self.assertEqual(stats["live_ssim"], 0.8)

    def test_requires_consecutive_recovery_and_margin(self):
        bins = [(kbps, 30, 1) for kbps in [500, 1200, 1099, 1100, 1100, 1100, 1100]]
        stats, events = simulate(bins, 1000, 1, 3, 100)
        self.assertEqual(events, [(1, "clips", 500), (6, "live", 1100)])
        self.assertEqual(stats["clips_s"], 5)

    def test_dip_shorter_than_cut_delay_is_ignored(self):
        bins = [(kbps, 30, 1) for kbps in [1100, 900, 1300, 900, 900, 1000]]
        _, events = simulate(bins, 1000, 2, 1, 0)
        self.assertEqual(events, [(5, "clips", 900)])

    def test_counts_only_completed_short_returns(self):
        bins = [(kbps, 30, 1) for kbps in [0, 1000, 0, 1000, 0]]
        stats, _ = simulate(bins, 1000, 1, 1, 0)
        self.assertEqual(stats["short_returns"], 1)
        self.assertEqual(stats["returns"], 2)
        self.assertEqual(stats["cuts"], 2)

    def test_high_bitrate_does_not_prove_live_picture_is_usable(self):
        stats, _ = simulate([(4500, 0, 0.5)] * 4, 2000, 1, 3, 0)
        self.assertEqual(stats["live_s"], 4)
        self.assertEqual(stats["active_live_s"], 0)
        self.assertEqual(stats["impaired_live_s"], 4)


class MatchedRunsTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)

    def capture(self, name, policy, seed, route="route"):
        folder = self.root / name
        folder.mkdir()
        report = dict(abr=policy, mode="repair", seed=seed, seconds=60, video_kbps=4500, latency_ms=1000,
                      source_sha256="video", receiver="patched", results=[dict(scenario="trace")])
        (folder / "report.json").write_text(json.dumps(report))
        (folder / "trace.csv").write_text(route)
        return folder

    def test_rebind_schedule_must_match_between_controllers(self):
        a = self.capture("a", "fight", 7)
        b = self.capture("b", "fight", 7)
        config = b / "report.json"
        report = json.loads(config.read_text())
        report.update(refresh_registration=True)
        config.write_text(json.dumps(report))
        self.assertEqual(match_runs([a, b])[str(b)], ("repair+refresh", "fight"))
        report.update(rebind=["3:a"])
        config.write_text(json.dumps(report))
        with self.assertRaisesRegex(ValueError, "Different source, route or settings"):
            match_runs([a, b])

    def test_recovery_flags_identify_distinct_policies(self):
        a = self.capture("a", "fight", 7)
        b = self.capture("b", "fight", 7)
        config = b / "report.json"
        report = json.loads(config.read_text())
        report.update(adaptive_registration=True, retry_handshake=True, recover_group=True)
        config.write_text(json.dumps(report))
        self.assertEqual(match_runs([a, b])[str(b)], ("repair+adaptive-reg+retry-handshake+recover-group", "fight"))

    def test_high_latency_repair_does_not_pool_with_registration_alone(self):
        a = self.capture("a", "calibrated", 23)
        b = self.capture("b", "calibrated", 23)
        for folder in (a, b):
            config = folder / "report.json"
            report = json.loads(config.read_text())
            report.update(rapid_registration=True, resume_repair=folder == b)
            config.write_text(json.dumps(report))
        matched = match_runs([a, b])
        self.assertNotEqual(matched[str(a)], matched[str(b)])

    def test_replay_and_keyframes_are_distinct_and_require_matching_intervals(self):
        a = self.capture("a", "fixed", 23)
        b = self.capture("b", "fixed", 23)
        config = b / "report.json"
        report = json.loads(config.read_text())
        report.update(paced_replay=True, recovery_keyframes=True, keyframe_seconds=1)
        config.write_text(json.dumps(report))
        self.assertEqual(match_runs([a, b])[str(b)], ("repair+paced-replay+recovery-idr", "fixed"))
        report.update(keyframe_seconds=2)
        config.write_text(json.dumps(report))
        with self.assertRaisesRegex(ValueError, "Different source, route or settings"):
            match_runs([a, b])

    def test_capacity_and_keyframe_policies_are_distinct(self):
        a = self.capture("a", "rebound", 23)
        b = self.capture("b", "rebound", 23)
        config = b / "report.json"
        report = json.loads(config.read_text())
        report.update(capacity_replay=True, settled_keyframes=True)
        config.write_text(json.dumps(report))
        self.assertEqual(match_runs([a, b])[str(b)], ("repair+capacity-replay+settled-idr", "rebound"))

    def test_link_replay_and_hybrid_keyframes_are_distinct(self):
        a = self.capture("a", "surge", 23)
        b = self.capture("b", "surge", 23)
        config = b / "report.json"
        report = json.loads(config.read_text())
        report.update(link_replay=True, hybrid_keyframes=True)
        config.write_text(json.dumps(report))
        self.assertEqual(match_runs([a, b])[str(b)], ("repair+link-replay+hybrid-idr", "surge"))

    def test_matched_policies_keep_routing_independent_of_replay(self):
        folders = []
        for i, options in enumerate([{}, {"confirmed_retries": True}, {"early_failover": True},
                                     {"low_delay_retries": True}, {"second_chance": True},
                                     {"gradual_rejoin": True}, {"second_chance": True, "priority_retries": True},
                                     {"emergency_cut": True, "fast_release": True},
                                     {"emergency_cut": True, "fast_release": True, "restore_peak": True, "capacity_probe": True},
                                     {"keyframe_pacing": True, "smooth_deadlines": True},
                                     {"keyframe_pacing": True, "pace_bursts": True, "adaptive_pacing": True, "hybrid_pacing": True},
                                     {"emergency_cut": True, "fast_release": True, "restore_peak": True},
                                     {"keyframe_pacing": True, "pace_bursts": True, "adaptive_pacing": True},
                                     {"delivery_aware": True}, {"keyframe_pacing": True}, {"keyframe_pacing": True, "pace_bursts": True}, {"emergency_cut": True},
                                     {"encoder_limit": [321, 405, 2000]}, {"encoder_limit": [339, 405, 2000]},
                                     {"adaptive_health": True}, {"media_recovery": True},
                                     {"link_replay": True}, {"link_replay": True, "confirmed_retries": False}]):
            folder = self.capture(str(i), "surge", 29)
            config = folder / "report.json"
            report = json.loads(config.read_text())
            report.update(rapid_registration=True, **options)
            config.write_text(json.dumps(report))
            folders.append(folder)
        self.assertEqual(len(set(match_runs(folders).values())), 23)

    def recovery(self, name, seed, sizes, delay=5):
        folder = self.capture(name, "surge", seed)
        report = json.loads((folder / "report.json").read_text())
        switcher = recovery_switches(sizes, len(sizes), 0, set(range(30 * len(sizes))))
        report.update(attempts=[{"switcher": switcher, "arrival_bytes_per_second": sizes}], retry_delay=delay,
                      verified_s=len(sizes), recovered=True)
        (folder / "recovery.json").write_text(json.dumps(report))
        return folder

    def test_latency_sweep_keeps_target_matched_per_trace(self):
        folders = []
        for seed, target in [(1, 4500), (2, 8000)]:
            for latency in [250, 4000]:
                folder = self.recovery(f"{seed}-{latency}", seed, [250000, 0])
                config = folder / "recovery.json"
                report = json.loads(config.read_text())
                report.update(video_kbps=target, latency_ms=latency)
                config.write_text(json.dumps(report))
                folders.append(folder)
        rows = list(compare(folders, latency_sweep=True))
        self.assertEqual({(r["latency_ms"], r["video_kbps"], r["runs"]) for r in rows},
                         {(250, None, 2), (4000, None, 2)})
        with self.assertRaisesRegex(ValueError, "same seeds"):
            list(compare(folders[:-1], latency_sweep=True))
        report.update(video_kbps=6000)
        config.write_text(json.dumps(report))
        with self.assertRaisesRegex(ValueError, "Different source"):
            list(compare(folders, latency_sweep=True))

    def test_grid_separates_rates_and_latency_but_checks_the_route(self):
        folders = []
        for i, (target, latency) in enumerate([(6000, 600), (6000, 1000), (10000, 1000)]):
            folder = self.recovery(str(i), 29, [1000000, 0, 500000])
            path = folder / "recovery.json"
            report = json.loads(path.read_text())
            report.update(video_kbps=target, latency_ms=latency)
            path.write_text(json.dumps(report))
            folders.append(folder)
        with self.assertRaisesRegex(ValueError, "Different source"):
            list(compare(folders))
        rows = list(compare(folders, grid=True))
        self.assertEqual(len(rows), 15)
        guard = next(row for row in rows if row["cutoff_kbps"] == 800 and row["return_kbps"] == 2000)
        self.assertEqual(guard["guard_verified_live_s"], 2)
        self.assertEqual(guard["guard_extra_clips_s"], 0)
        self.assertEqual(guard["bad_live_above_2mbps_s"], 0)
        self.assertIsNone(next(row for row in rows if row["cutoff_kbps"] == 1500)["guard_verified_live_s"])
        self.assertEqual({(r["video_kbps"], r["latency_ms"]) for r in rows},
                         {(6000, 600), (6000, 1000), (10000, 1000)})
        for row in rows:
            self.assertEqual((row["mean_received_kbps"], row["peak_received_kbps"], row["zero_delivery_s"]),
                             (4000, 8000, 1))
        (folders[0] / "trace.csv").write_text("different")
        with self.assertRaisesRegex(ValueError, "Different source"):
            list(compare(folders, grid=True))

    def test_recovery_compares_time_and_includes_failed_checks(self):
        a = self.recovery("a", 19, [0] * 4)
        b = self.recovery("b", 20, [300000] * 2)
        path = b / "recovery.json"
        report = json.loads(path.read_text())
        report.update(recovered=False)
        report["attempts"].insert(0, {"status": "disconnected"})
        path.write_text(json.dumps(report))
        rows = list(compare([a, b]))
        self.assertEqual(len(rows), 5)
        for row in rows:
            self.assertEqual((row["runs"], row["recovered"]), (2, 1))
            self.assertEqual((row["attempts"], row["measured_attempts"]), (3, 2))
            self.assertEqual((row["measured_s"], row["clips_s"], row["verified_live_pct"]), (6, 3, 50))

    def test_recovery_refuses_different_reconnect_delays(self):
        a = self.recovery("a", 19, [0])
        b = self.recovery("b", 19, [0], delay=2)
        with self.assertRaisesRegex(ValueError, "Different source, route or settings"):
            list(compare([a, b]))

    def test_recovery_refuses_missing_switcher_coverage(self):
        folder = self.recovery("a", 19, [0])
        path = folder / "recovery.json"
        report = json.loads(path.read_text())
        report["attempts"][0]["switcher"]["seconds"] = 2
        path.write_text(json.dumps(report))
        with self.assertRaisesRegex(ValueError, "Inconsistent switcher coverage"):
            list(compare([folder]))

    def test_refuses_unpaired_seeds(self):
        with self.assertRaisesRegex(ValueError, "same seeds"):
            match_runs([self.capture("a", "fight", 7), self.capture("b", "recovery", 19)])

    def test_refuses_different_routes_for_same_seed(self):
        with self.assertRaisesRegex(ValueError, "Different source, route or settings"):
            match_runs([self.capture("a", "fight", 7), self.capture("b", "recovery", 7, "other")])

    def test_refuses_repeated_policy(self):
        with self.assertRaisesRegex(ValueError, "Repeated policy"):
            match_runs([self.capture("a", "fight", 7), self.capture("b", "fight", 7)])

    def test_pools_live_quality_by_time(self):
        folders = [self.capture("a", "fight", 7), self.capture("b", "fight", 19)]
        rows = []
        for folder, rate, quality in zip(folders, [0, 1000], [0.2, 1]):
            result, _ = simulate([(rate, 30, quality)] * 3, 800, 1, 1, 0)
            rows.append(dict(run=str(folder), basis="arrival", **result))
        total, = aggregate(rows, match_runs(folders))
        self.assertEqual(total["seconds"], 6)
        self.assertEqual(total["active_live_pct"], 66.67)
        self.assertEqual(total["live_ssim"], 0.8)
