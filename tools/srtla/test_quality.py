import struct
import unittest

from quality import audio_windows, slot_metrics


class AudioTests(unittest.TestCase):
    def test_silence_at_both_ends(self):
        loud = struct.pack("<160h", *([1000, -1000] * 80))
        quiet = bytes(320)
        result = audio_windows(quiet * 3 + loud * 42 + quiet * 5, 1)
        self.assertEqual(result, dict(tone_pct=84, quiet_ms=160, longest_quiet_ms=100))

    def test_short_measurement_is_rejected(self):
        with self.assertRaises(ValueError):
            audio_windows(bytes(319), 1)


class SlotTests(unittest.TestCase):
    def test_scheduled_low_rate_and_lost_picture(self):
        result = slot_metrics([1] * 18, {0, 6, 12}, {0, 12}, set(range(18)))
        self.assertEqual(result["intentional_skips"], 15)
        self.assertEqual(result["lost_video_slots"], 1)
        self.assertEqual(result["active_av_pct"], 66.67)
        self.assertEqual(result["usable_pct"], 11.11)

    def test_no_leading_video_and_impaired_audio(self):
        result = slot_metrics([1, 1, 0.8, 1, 1], {0, 1}, {1}, {0, 1, 2, 4})
        self.assertEqual(result["active_av_pct"], 40)
        self.assertEqual(result["usable_pct"], 20)

    def test_rounding_does_not_hide_impaired_slots(self):
        expected = set(range(54000))
        result = slot_metrics([1] * 54000, expected, expected - {7}, expected)
        self.assertEqual(result["usable_pct"], 100)
        self.assertEqual(result["impaired_slots"], 1)
