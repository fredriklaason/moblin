import shutil
import subprocess
import tempfile
import unittest
from array import array
from pathlib import Path

from receiver_health import analyze, audio_findings, covered, intervals, video_findings


def frames(indices, keys=(0,), fps=30, origin=1.0):
    return [(origin + index / fps, index in keys) for index in indices]


class VideoTests(unittest.TestCase):
    def test_gap_is_missing_and_taints_until_keyframe(self):
        indices = [i for i in range(60) if i not in (10, 11)]
        result = video_findings(frames(indices, keys=(0, 30)), [None] + [5.0] * 57)
        self.assertEqual(result["missing"], [10, 11])
        self.assertEqual(result["tainted"], list(range(12, 30)))
        self.assertEqual(result["repeated"], [])

    def test_expected_count_adds_leading_and_trailing_loss(self):
        result = video_findings(frames(range(3, 8), keys=(3,)), [None] + [5.0] * 4, expected=10)
        self.assertEqual(result["missing"], [0, 1, 2, 8, 9])

    def test_corrupt_packet_maps_to_presented_frame(self):
        result = video_findings(frames(range(40), keys=(0, 30)), [None] + [5.0] * 39, corrupt=[1.0 + 20 / 30])
        self.assertEqual(result["corrupt"], [20])
        self.assertEqual(result["tainted"], list(range(20, 30)))

    def test_frozen_run_inside_motion_is_repeated(self):
        diffs = [None] + [5.0] * 19 + [0.0] * 5 + [5.0] * 15
        result = video_findings(frames(range(40)), diffs)
        self.assertEqual(result["repeated"], list(range(20, 25)))

    def test_static_shot_and_short_duplicates_are_ignored(self):
        self.assertEqual(video_findings(frames(range(40)), [None] + [0.0] * 39)["repeated"], [])
        diffs = [None] + [5.0] * 19 + [0.0] * 2 + [5.0] * 18
        self.assertEqual(video_findings(frames(range(40)), diffs)["repeated"], [])


class AudioTests(unittest.TestCase):
    def tone(self, count):
        return [1000, -1000] * (512 * count)

    def test_timestamp_gap(self):
        audio = [(1.0, 1024, 48000), (1.0 + 2048 / 48000, 1024, 48000)]
        events = audio_findings(audio, array("h", self.tone(2)))
        self.assertEqual([event["kind"] for event in events], ["gap"])

    def test_digital_dropout_between_loud_audio(self):
        audio = [(1.0 + i * 1024 / 48000, 1024, 48000) for i in range(6)]
        pcm = array("h", self.tone(2) + [0] * 2048 + self.tone(2))
        events = audio_findings(audio, pcm)
        self.assertEqual([event["kind"] for event in events], ["dropout"])
        self.assertEqual(covered(events), [1, 2])

    def test_normal_silence_is_ignored(self):
        audio = [(1.0 + i * 1024 / 48000, 1024, 48000) for i in range(6)]
        self.assertEqual(audio_findings(audio, array("h", [0] * 6144)), [])
        fade = [round(1000 * (1 - i / 3072)) * (1 if i % 2 else -1) for i in range(3072)]
        self.assertEqual(audio_findings(audio, array("h", fade + [0] * 3072)), [])


class IntervalTests(unittest.TestCase):
    def test_intervals(self):
        self.assertEqual(intervals([5, 1, 2, 3, 7, 8]), [[1, 3], [5, 5], [7, 8]])


@unittest.skipUnless(shutil.which("ffmpeg") and shutil.which("ffprobe"), "needs ffmpeg")
class StreamTests(unittest.TestCase):
    def make(self, folder, video, audio):
        path = Path(folder, "clip.ts")
        subprocess.run(["ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", video, "-f", "lavfi", "-i", audio,
                        "-t", "3", "-c:v", "libx264", "-preset", "ultrafast", "-g", "30", "-bf", "0",
                        "-c:a", "aac", "-output_ts_offset", "1", "-f", "mpegts", path], check=True)
        return path

    def test_clean_static_and_silent_stream(self):
        with tempfile.TemporaryDirectory() as folder:
            path = self.make(folder, "color=gray:size=320x180:rate=30", "anullsrc=r=48000:cl=mono")
            report = analyze(path)
            self.assertEqual(report["frames"]["impaired"], [])
            self.assertGreater(report["decoded"]["video"], 80)

    def test_missing_audio_track_is_not_a_clean_stream(self):
        with tempfile.TemporaryDirectory() as folder:
            path = self.make(folder, "testsrc2=size=320x180:rate=30", "sine=frequency=440:sample_rate=48000")
            silent = Path(folder, "video-only.ts")
            subprocess.run(["ffmpeg", "-v", "error", "-i", path, "-an", "-c", "copy", silent], check=True)
            result = analyze(silent)
            self.assertEqual(result["audio_events"][0]["kind"], "absent")
            self.assertEqual(len(result["frames"]["audio"]), 90)

    def test_lost_packets_are_found(self):
        with tempfile.TemporaryDirectory() as folder:
            path = self.make(folder, "testsrc2=size=320x180:rate=30", "sine=frequency=440:sample_rate=48000")
            data = path.read_bytes()
            cut = len(data) // 188 // 2 * 188
            path.write_bytes(data[:cut] + data[cut + 188 * 40:])
            report = analyze(path)
            self.assertTrue(report["frames"]["missing"] or report["frames"]["corrupt"])
            visible = report["frames"]["visible"]
            self.assertLessEqual(visible[-1] - visible[0], 30)
            self.assertTrue(report["first"] < visible[0] and visible[-1] < report["last"])
