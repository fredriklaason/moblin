import csv
import shutil
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

from live_health import LiveHealth, monitor, sample_alerts

DECODER = Path(__file__).parent / ".build/health"


class LiveHealthTests(unittest.TestCase):
    def setUp(self):
        self.detector = LiveHealth()

    def video(self, tick, flags=0, motion=5):
        self.detector.observe(tick * 33_333_333, "video", tick * 33333, 33333, motion, flags)
        return self.detector.state(tick * 33_333_333)

    def test_scoring_never_backdates_an_alert_to_packet_pts(self):
        events = [dict(uptime_ns=1, state="clear", pts_us=0),
                  dict(uptime_ns=33333335, state="corrupt", pts_us=0),
                  dict(uptime_ns=100000001, state="clear", pts_us=0)]
        self.assertEqual(list(sample_alerts(events, 1, 4)), ["clear", "clear", "corrupt", "clear"])

    def test_loss_does_not_change_earlier_decisions(self):
        self.assertEqual(self.video(0, 1), "clear")
        self.assertEqual(self.video(1), "clear")
        self.assertEqual(self.video(3), "corrupt")
        self.assertEqual(self.video(4), "corrupt")
        self.assertEqual(self.video(5, 1), "clear")

    def test_corrupt_keyframe_does_not_clear_alert(self):
        self.detector.observe(0, "error", 33333, 0, 1, 2)
        self.assertEqual(self.video(0, 1), "corrupt")
        self.assertEqual(self.video(1, 1), "corrupt")
        self.assertEqual(self.video(2, 3), "corrupt")
        self.assertEqual(self.video(3, 1), "clear")

    def test_wall_clock_can_raise_an_alarm_without_new_input(self):
        self.assertEqual(self.detector.state(0), "waiting")
        self.video(0, 1)
        self.detector.observe(0, "audio", 0, 21333, 1000, 0)
        self.assertEqual(self.detector.state(199_999_999), "clear")
        self.assertEqual(self.detector.state(200_000_000), "video-stall+audio-stall")

    def test_static_start_and_freeze_after_motion(self):
        for i in range(5):
            self.assertEqual(self.video(i, motion=0), "clear")
        self.video(5)
        for i in range(6, 9):
            self.assertNotIn("freeze", self.video(i, motion=0))
        self.assertIn("freeze", self.video(9, motion=0))
        self.assertNotIn("freeze", self.video(10))

    def test_silence_requires_preceding_audio(self):
        for i, level in enumerate([0, 0, 900, 0, 0, 900]):
            t = i * 21333
            self.detector.observe(t * 1000, "audio", t, 21333, level, 0)
            self.assertEqual(self.detector.state(t * 1000), "silence" if i == 4 else "clear")


@unittest.skipUnless(DECODER.exists() and shutil.which("ffmpeg"), "build the live decoder first")
class LiveDecoderTests(unittest.TestCase):
    def test_alert_is_visible_before_end_of_stream(self):
        with tempfile.TemporaryDirectory() as temp:
            folder = Path(temp)
            data = subprocess.check_output([
                "ffmpeg", "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30",
                "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000", "-t", "3",
                "-c:v", "libx264", "-preset", "ultrafast", "-g", "30", "-bf", "0",
                "-c:a", "aac", "-f", "mpegts", "-",
            ])
            offset = len(data) // 376 * 188
            log = folder / "live-health.csv"
            with (folder / "received.ts").open("wb", buffering=0) as source, monitor(folder, DECODER):
                source.write(data[:offset])
                deadline = time.monotonic() + 3
                while time.monotonic() < deadline:
                    if log.exists() and "video-stall" in log.read_text():
                        break
                    time.sleep(0.01)
                prefix = log.read_bytes()
                self.assertIn(b"video-stall", prefix)
                self.assertIn(b",video,", prefix)
                self.assertIn(b",audio,", prefix)
                source.write(data[offset:])
            self.assertTrue(log.read_bytes().startswith(prefix))
            with log.open() as file:
                rows = list(csv.DictReader(file))
            self.assertEqual(sum(r["kind"] == "video" for r in rows), 90)
            self.assertEqual(rows[-1]["state"], "clear")
