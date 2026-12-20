import unittest

from recovery_window import window_stats


class RecoveryWindowTests(unittest.TestCase):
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
