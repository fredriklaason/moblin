import unittest

from recovery_window import controller_stats, window_stats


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
