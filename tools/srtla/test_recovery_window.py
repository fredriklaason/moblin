import unittest

from recovery_window import controller_stats, verified_rate_frame, window_stats


class RecoveryWindowTests(unittest.TestCase):
    def test_counts_only_new_cuts_and_keeps_zero_delivery(self):
        rows = [dict(uptime_ns=t * 1000000000, delivery_cuts=dc, emergency_cuts=ec,
                     requested_bps=4000000, applied_bps=rate, delivered_bps=bps)
                for t, dc, ec, rate, bps in [(10, 2, 1, 2000000, "9000000"),
                                             (11, 2, 1, 2000000, ""),
                                             (12, 3, 1, 4000000, "0"),
                                             (13, 3, 2, 2000000, "2000000"),
                                             (14, 4, 3, 1000000, "1000000")]]
        result = controller_stats(rows, 10, 1, 4)
        self.assertEqual(result["delivery_cuts"], 1)
        self.assertEqual(result["first_delivery_cut_s"], 2)
        self.assertEqual(result["emergency_cuts"], 1)
        self.assertEqual(result["first_emergency_cut_s"], 3)
        self.assertEqual(result["limited_ticks"], 2)
        self.assertEqual(result["acknowledged_kbps"], 1000)

    def test_recovery_steps_and_budget_use_only_window_samples(self):
        rows = [dict(uptime_ns=t * 1000000000, delivery_cuts=0, emergency_cuts=0,
                     requested_bps=4000000, applied_bps=4000000, delivered_bps="",
                     fast_steps=fast, restore_steps=restore, pacing_kbps=rate, hold_budget_ms=budget)
                for t, fast, restore, rate, budget in [(10, 2, 1, 1500, 0), (11, 3, 1, 4000, 110),
                                                       (12, 3, 2, 6000, 200), (13, 4, 3, 7000, 25)]]
        result = controller_stats(rows, 10, 1, 3)
        self.assertEqual((result["fast_steps"], result["restore_steps"]), (1, 1))
        self.assertEqual((result["first_fast_step_s"], result["first_restore_step_s"]), (1, 2))
        self.assertEqual((result["mean_pacing_kbps"], result["min_hold_budget_ms"]), (5000, 110))

    def test_hybrid_pacing_and_probe_activity_in_a_window(self):
        rows = [dict(uptime_ns=t * 1000000000, requested_bps=4000000, applied_bps=4000000,
                     delivered_bps="", pacing_kbps="10000", hold_budget_ms=200,
                     adaptive_active=active, smooth_releases=smooth, deadline_releases=deadline,
                     probe_steps=steps, probe_backoffs=backoffs)
                for t, active, smooth, deadline, steps, backoffs in [
                    (10, "1", "3", "7", 1, 0), (11, "0", "7", "8", 2, 0),
                    (12, "1", "9", "8", 2, 1), (13, "1", "10", "9", 3, 1)]]
        result = controller_stats(rows, 10, 1, 3)
        self.assertEqual(result["adaptive_ticks"], 1)
        self.assertEqual((result["smooth_releases"], result["deadline_releases"]), (6, 1))
        self.assertEqual((result["probe_steps"], result["probe_backoffs"]), (1, 1))
        self.assertEqual((result["first_probe_step_s"], result["first_probe_backoff_s"]), (1, 2))

    def test_verified_rate_requires_continuous_delivery_and_encoder_target(self):
        attempt = dict(verified_ranges=[[0, 20], [20, 85]])
        rows = [dict(frame=i, target_kbps=3999 if i == 42 else 4000) for i in range(10, 73)]
        self.assertIsNone(verified_rate_frame(attempt, rows[:-1], 4000))
        self.assertEqual(verified_rate_frame(attempt, rows, 4000), 43)

    def test_clips_streaks_at_window_edges(self):
        attempt = dict(verified_ranges=[[325, 360], [365, 395], [399, 460]],
                       keyframes=[338, 360, 365, 400, 429], verified_video_keyframes=[338, 365, 400, 429])
        result = window_stats(attempt, 339, 429)
        self.assertEqual(result["longest_run"], 30)
        self.assertEqual(result["first_sustained_frame"], 365)
        self.assertEqual(result["verified_frames"], 81)
        self.assertEqual(result["keyframes"], 3)
        self.assertEqual(result["matched_keys"], 2)
        self.assertEqual(result["usable_keys"], 1)

    def test_preserves_breaks_from_arrival_gaps(self):
        attempt = dict(verified_ranges=[[330, 355], [355, 384]], keyframes=[], verified_video_keyframes=[])
        result = window_stats(attempt, 339, 429)
        self.assertEqual(result["sustained"], 0)
        self.assertIsNone(result["first_sustained_frame"])
