import unittest

from score_receiver import score


class ReceiverScoreTests(unittest.TestCase):
    def test_scoring_skips_startup_and_keeps_missed_damage(self):
        attempt = dict(first_encoded_frame=5, encoded_frames=10, verified_frames=7,
                       verified_ranges=[[5, 7], [10, 15]])
        result = score(attempt, [0, 3, 6, 7, 9, 15])
        self.assertEqual(result, dict(total=10, damage=3, detected=2, missed=1, false_alarms=1))

    def test_hide_and_return_costs_use_truth_only_after_deciding(self):
        attempt = dict(first_encoded_frame=4, encoded_frames=60, verified_frames=48,
                       verified_ranges=[[16, 64]], first_frame=4, switcher=dict(seconds=2),
                       arrival_bytes_per_second=[500000, 500000])
        result = score(attempt, list(range(4, 14)))
        self.assertEqual(result["live_damage"], 12)
        self.assertEqual(result["remaining_damage"], 9)
        self.assertEqual(result["hidden_damage"], 3)
        self.assertEqual(result["hidden_good"], 28)
        faster = score(attempt, list(range(4, 14)), 6)
        self.assertEqual(faster["hidden_good"], 4)
        self.assertEqual(faster["remaining_damage"], 9)
        attempt["arrival_bytes_per_second"] = [0, 500000]
        self.assertEqual(score(attempt, list(range(4, 14)))["hidden_good"], 18)
