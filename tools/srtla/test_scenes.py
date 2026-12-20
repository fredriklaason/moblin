import unittest

from scenes import PROFILES, classify, replay, score_run


def scenes(rates):
    return list(replay([(rate, 30, 0.9) for rate in rates], [50] * len(rates), PROFILES["defaults"]))


class SceneTests(unittest.TestCase):
    def test_belabox_thresholds_and_sentinels(self):
        for rate, rtt, expected in [(None, 0, "brb"), (0, 0, "brb"), (1, 0, "previous"),
                                    (800, 0, "low"), (801, 2499, "normal"), (3000, 2500, "low")]:
            self.assertEqual(classify(rate, rtt, *PROFILES["defaults"]), expected)
        self.assertEqual(classify(400, 50, *PROFILES["example"]), "brb")
        self.assertEqual(classify(401, 50, *PROFILES["example"]), "low")

    def test_five_retries_after_the_first_changed_sample(self):
        result = scenes([800] * 6 + [801] * 7)
        self.assertEqual([r[0] for r in result], ["normal"] * 6 + ["low"] * 6 + ["normal"])
        self.assertEqual(score_run(result, True)["clips_s"], 6)
        self.assertEqual(score_run(result, False)["clips_s"], 0)

    def test_instant_recovery_from_offline(self):
        result = scenes([0] * 6 + [900, 900])
        self.assertEqual([r[0] for r in result][-2:], ["brb", "normal"])

    def test_distinct_low_and_offline_streaks_do_not_combine(self):
        result = scenes([700] * 5 + [0] * 5 + [1200])
        self.assertEqual(score_run(result, True)["cuts"], 0)

    def test_incomplete_rtt_is_rejected(self):
        with self.assertRaises(ValueError):
            list(replay([(900, 30, 1)], [], PROFILES["defaults"]))
