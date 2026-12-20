import json
import math
import os
import struct
import subprocess
import tempfile
import unittest
from collections import Counter
from pathlib import Path

from quality import availability, compare, measure_tone

HERE = Path(__file__).resolve().parent
ENCODER = Path(os.environ.get("HARNESS_TEST_ENCODER", HERE / ".build/encode"))
STEPS = (1, 2, 6)
SIZES = ((1280, 720), (640, 360), (320, 180))
SCHEDULE = [(45, 0, 2500), (45, 1, 800), (45, 2, 150), (45, 3, 0), (30, 0, 2500), (15, 2, 100), (15, 1, 500)]
VIDEO_PID, AUDIO_PID = 0x100, 0x101


def commands():
    return [(tier, kbps) for count, tier, kbps in SCHEDULE for _ in range(count)]


def expected_video(ticks):
    shown, since, frames = -1, 0, []
    for i, (tier, _) in enumerate(ticks):
        since += 1
        if tier != 3 and (tier != shown or since >= STEPS[tier]):
            frames.append((i, SIZES[tier], tier != shown))
            since = 0
        shown = -1 if tier == 3 else tier
    return frames


def parse(packet):
    assert packet[0] == 0x47
    pid = (packet[1] & 0x1F) << 8 | packet[2]
    control = packet[3] >> 4 & 3
    pcr = None
    if control & 2 and packet[4] and packet[5] & 0x10:
        b = packet[6:12]
        pcr = (b[0] << 25 | b[1] << 17 | b[2] << 9 | b[3] << 1 | b[4] >> 7) * 300 + ((b[4] & 1) << 8 | b[5])
    start = 5 + packet[4] if control & 2 else 4
    pts = None
    if packet[1] & 0x40 and control & 1 and packet[start:start + 3] == b"\0\0\1" and packet[start + 7] & 0x80:
        q = packet[start + 9:start + 14]
        pts = (q[0] >> 1 & 7) << 30 | q[1] << 22 | (q[2] >> 1) << 15 | q[3] << 7 | q[4] >> 1
    return pid, bool(control & 1), pcr, pts, packet[3] & 0xF


def packets(data):
    for offset in range(0, len(data), 188):
        pid, payload, pcr, _, _ = parse(data[offset:offset + 188])
        yield pid, payload, pcr is not None


def run(source, ticks, first=0, requests=(), reports=None, interval=1):
    chunks = []
    with subprocess.Popen([ENCODER, source, str(len(ticks)), "2500", str(first)], stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                          env=dict(os.environ, HARNESS_KEYFRAME_SECONDS=str(interval))) as helper:
        for i, (tier, kbps) in enumerate(ticks):
            flags = (i in requests) << 31 | (reports is not None) << 30
            helper.stdin.write(struct.pack(">I", flags | tier << 24 | kbps))
            helper.stdin.flush()
            (size,) = struct.unpack(">I", helper.stdout.read(4))
            if reports is not None:
                if size >> 31:
                    reports.append(i)
                size &= 0x7fffffff
            chunks.append(helper.stdout.read(size))
        helper.stdin.close()
        assert helper.wait() == 0
    return chunks


def check_pcr_and_continuity(test, data):
    pcrs, counters, audio = [], {}, []
    for offset in range(0, len(data), 188):
        pid, payload, pcr, pts, cc = parse(data[offset:offset + 188])
        if pid in counters:
            test.assertEqual(cc, (counters[pid] + payload) % 16, f"pid {pid} at {offset // 188}")
        counters[pid] = cc
        if pid == VIDEO_PID and pcr is not None:
            pcrs.append(pcr)
        if pid == AUDIO_PID and pts is not None and pcrs:
            audio.append((pts, pcrs[-1]))
    gaps = [b - a for a, b in zip(pcrs, pcrs[1:])]
    test.assertGreater(min(gaps), 0)
    test.assertLessEqual(max(gaps), 27_000 * 102)
    test.assertTrue(all(pcr <= pts * 300 for pts, pcr in audio))


def decode_errors(path):
    result = subprocess.run(["ffmpeg", "-v", "error", "-xerror", "-i", path, "-fps_mode", "passthrough",
                             "-enc_time_base:v", "demux", "-f", "null", "-"], capture_output=True, text=True)
    return result.returncode, result.stderr


class EncoderTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not ENCODER.exists():
            raise unittest.SkipTest(f"{ENCODER} is not built")
        temp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(temp.cleanup)
        cls.folder = Path(temp.name)
        source = cls.folder / "reference.mkv"
        ticks = commands()
        subprocess.run(["ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=30",
                        "-f", "lavfi", "-i", "sine=frequency=997:sample_rate=48000", "-t", str(len(ticks) / 30),
                        "-map", "0:v:0", "-map", "1:a:0", "-vf", "format=yuv420p", "-c:v", "libx264",
                        "-preset", "ultrafast", "-qp", "0", "-bf", "0", "-c:a", "aac", "-b:a", "128k", source],
                       check=True)
        cls.chunks = run(source, ticks)
        cls.ticks = ticks
        cls.output = cls.folder / "encoded.ts"
        cls.output.write_bytes(b"".join(cls.chunks))
        sizes = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "a", "-show_entries", "packet=size",
                                "-of", "csv=p=0", source], capture_output=True, text=True, check=True).stdout.split()
        cls.audio_frames = len(sizes)
        cls.aac_kbps = sum(int(size.strip(",")) for size in sizes) * 8 * 48000 / 1024 / len(sizes) / 1000
        cls.source = source
        probe = subprocess.run(["ffprobe", "-v", "error", "-show_entries",
                                "frame=media_type,pts_time,width,height,key_frame,pict_type,nb_samples",
                                "-of", "json", cls.output], capture_output=True, text=True, check=True)
        cls.frames = json.loads(probe.stdout)["frames"]

    def test_requested_keyframes_match_decoded_pictures_at_each_cadence(self):
        for tier, step in enumerate(STEPS):
            with self.subTest(tier=tier):
                reports = []
                ticks = [(tier, 1800)] * len(self.ticks)
                chunks = run(self.source, ticks, requests={37}, reports=reports, interval=2)
                first = math.ceil(37 / step) * step
                self.assertEqual(reports, [0, *range(first, len(ticks), 60)])
                path = self.folder / f"request-{tier}.ts"
                path.write_bytes(b"".join(chunks))
                self.assertEqual(decode_errors(path), (0, ""))
                probe = subprocess.check_output(["ffprobe", "-v", "error", "-select_streams", "v",
                                                 "-show_entries", "frame=pts_time,key_frame", "-of", "json", path])
                frames = json.loads(probe)["frames"]
                times = [round((float(f["pts_time"]) - 1) * 30) for f in frames]
                self.assertEqual(times, list(range(0, len(ticks), step)))
                self.assertEqual([t for t, f in zip(times, frames) if f["key_frame"]], reports)

    def test_resume_between_keyframes_preserves_source_clock(self):
        from reconnect import audible, pictures
        first = 83
        ticks = [(0, 2500)] * (len(self.ticks) - first)
        path = self.folder / "resume.ts"
        path.write_bytes(b"".join(run(self.source, ticks, first)))
        self.assertEqual(decode_errors(path)[0], 0)
        self.assertEqual(sorted(pictures(path)), list(range(first, len(self.ticks))))
        audio = audible(path)
        self.assertTrue(first <= min(audio) <= first + 1)
        self.assertGreaterEqual(max(audio), len(self.ticks) - 2)

    def test_chunks_are_whole_ts_packets(self):
        self.assertTrue(all(len(chunk) % 188 == 0 for chunk in self.chunks))

    def test_decodes_without_errors(self):
        self.assertEqual(decode_errors(self.output), (0, ""))

    def test_video_tiers_cadence_and_idr(self):
        video = [f for f in self.frames if f["media_type"] == "video"]
        origin = float(video[0]["pts_time"])
        actual = [(round((float(f["pts_time"]) - origin) * 30), (f["width"], f["height"]), f["pict_type"] == "I")
                  for f in video]
        expected = expected_video(self.ticks)
        self.assertEqual([(i, size) for i, size, _ in actual], [(i, size) for i, size, _ in expected])
        for (i, _, key), (_, _, idr) in zip(actual, expected):
            if idr:
                self.assertTrue(key, f"tick {i} lacks IDR")

    def test_audio_is_complete_and_contiguous(self):
        audio = [f for f in self.frames if f["media_type"] == "audio"]
        self.assertEqual(len(audio), self.audio_frames)
        origin = float(audio[0]["pts_time"])
        drift = max(abs(float(f["pts_time"]) - origin - i * 1024 / 48000) for i, f in enumerate(audio))
        self.assertLess(drift, 0.0015)

    def test_audio_only_overhead(self):
        start, end = 136, 179
        counts = Counter()
        for chunk in self.chunks[start:end]:
            for pid, payload, pcr in packets(chunk):
                counts[pid, payload, pcr] += 1
                if pid == VIDEO_PID:
                    self.assertEqual((payload, pcr), (False, True))
        kbps = sum(len(c) for c in self.chunks[start:end]) * 8 * 30 / (end - start) / 1000
        self.assertLess(kbps, self.aac_kbps * 1.4)
        self.assertLessEqual(counts[VIDEO_PID, False, True], (end - start) / 3 + 1)

    def test_pictures_match_source(self):
        def gray(path):
            raw = subprocess.run(["ffmpeg", "-v", "error", "-i", path, "-map", "0:v", "-fps_mode", "passthrough",
                                  "-vf", "scale=160:90:flags=area,format=gray", "-f", "rawvideo", "-"],
                                 capture_output=True, check=True).stdout
            return [raw[i:i + 14400] for i in range(0, len(raw), 14400)]

        source = gray(self.source)
        encoded = gray(self.output)
        expected = expected_video(self.ticks)
        self.assertEqual(len(encoded), len(expected))
        for picture, (tick, size, _) in zip(encoded, expected):
            error = sum((a - b) ** 2 for a, b in zip(picture, source[tick])) / 14400
            psnr = 10 * math.log10(255 ** 2 / max(error, 1e-9))
            self.assertGreater(psnr, 24, f"tick {tick} at {size}")

    def test_resolution_switches_keep_timeline(self):
        received = self.folder / "received.ts"
        received.write_bytes(self.output.read_bytes())
        seconds = len(self.ticks) // 30
        quality, wire = compare(self.folder, seconds, self.output, self.source, snapshot=False)
        slots = availability(self.output, received, wire)
        self.assertEqual(len(wire), len(self.ticks))
        self.assertEqual(quality["wire"]["min_ssim_y"], 1)
        self.assertEqual(slots["scheduled_video_slots"], len(expected_video(self.ticks)))
        self.assertEqual(slots["lost_video_slots"], 0)
        self.assertEqual(slots["missing_audio_slots"], 0)
        self.assertEqual(measure_tone(self.output, received, seconds)["quiet_ms"], 0)

    def test_pcr_and_continuity(self):
        check_pcr_and_continuity(self, self.output.read_bytes())

    def test_starts_and_ends_audio_only(self):
        ticks = [(3, 0)] * 30 + [(2, 200)] * 30 + [(3, 0)] * 30 + [(1, 600)] * 30 + [(3, 0)] * 120
        chunks = run(self.source, ticks)
        output = self.folder / "audio-first.ts"
        output.write_bytes(b"".join(chunks))
        self.assertEqual(decode_errors(output), (0, ""))
        check_pcr_and_continuity(self, output.read_bytes())
        self.assertFalse(any(payload for chunk in chunks[:30] for pid, payload, _ in packets(chunk) if pid == VIDEO_PID))
        probe = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "v", "-show_entries",
                                "frame=pict_type,width", "-of", "csv=p=0", output],
                               capture_output=True, text=True, check=True).stdout.split()
        self.assertEqual([line.strip(",") for line in probe], ["320,I", *["320,P"] * 4] + ["640,I", *["640,P"] * 14])

    def test_rejects_unknown_tier(self):
        result = subprocess.run([ENCODER, self.source, "1", "2500"], input=struct.pack(">I", 4 << 24 | 500),
                                capture_output=True)
        self.assertNotEqual(result.returncode, 0)

if __name__ == "__main__":
    unittest.main()
