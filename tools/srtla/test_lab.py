import csv
import ipaddress
import struct
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

from radio import read_trace, roam


class LabTests(unittest.TestCase):
    def test_recovery_experiments_require_compatible_modes(self):
        for flags, message in [
            (["--second-chance", "--mode", "experimental"], "requires the Swift sender"),
            (["--delivery-aware"], "require --abr surge"),
            (["--emergency-cut", "--abr", "fight"], "require --abr surge"),
            (["--hybrid-pacing"], "requires --adaptive-pacing"),
            (["--smooth-deadlines"], "requires --keyframe-pacing"),
            (["--capacity-probe"], "requires --restore-peak"),
            (["--restore-peak"], "requires --fast-release"),
            (["--fast-release"], "requires --emergency-cut"),
            (["--adaptive-pacing", "--abr", "surge"], "requires --pace-bursts"),
            (["--adaptive-pacing", "--keyframe-pacing", "--pace-bursts", "--abr", "fight"], "and --abr surge"),
            (["--pace-bursts"], "requires --keyframe-pacing"),
            (["--keyframe-pacing"], "requires --abr and the Swift sender"),
            (["--live-health"], "requires a full-frame --abr"),
            (["--priority-retries"], "requires --second-chance and --abr"),
            (["--gradual-rejoin"], "requires link health tracking"),
            (["--adaptive-health"], "requires link health tracking"),
            (["--media-recovery"], "requires --recovery-keyframes"),
            (["--low-delay-retries"], "requires a mode with alternate retransmissions"),
            (["--early-failover"], "requires a mode with link health tracking"),
            (["--confirmed-retries"], "require registration refresh"),
            (["--no-confirmed-retries"], "require registration refresh"),
            (["--link-replay"], "require --rapid-registration"),
            (["--hybrid-keyframes"], "require a live --abr"),
            (["--link-replay", "--capacity-replay"], "not allowed"),
            (["--hybrid-keyframes", "--settled-keyframes"], "not allowed"),
        ]:
            with self.subTest(flags=flags):
                result = subprocess.run([sys.executable, Path(__file__).with_name("harness.py"), *flags, "--list"],
                                        text=True, capture_output=True)
                self.assertEqual(result.returncode, 2)
                self.assertIn(message, result.stderr)

    def test_seeded_soak(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "soak.csv"
            for count in (2, 3):
                roam(path, 120, 11, count)
                first = path.read_bytes()
                routes = read_trace(path, 120)
                self.assertEqual(len(routes), count)
                self.assertTrue(all(any(not row.up_mbps for row in rows) for rows in routes.values()))
                self.assertTrue(all(any(row.up_mbps for row in group) for group in zip(*routes.values())))
                self.assertTrue(all(rows[-1].up_mbps > 0 for rows in routes.values()))
                roam(path, 120, 11, count)
                self.assertEqual(first, path.read_bytes())

    def test_pcap_replay(self):
        with tempfile.TemporaryDirectory() as temp:
            folder = Path(temp)
            path = folder / "test.pcap"
            with path.open("wb") as file:
                file.write(struct.pack("<IHHIIII", 0xa1b2c3d4, 2, 4, 0, 0, 256, 1))
                for second in range(5):
                    for link in (1, 2):
                        sender = ipaddress.ip_address(f"192.0.2.{link}").packed
                        server = ipaddress.ip_address("192.0.2.3").packed
                        data = struct.pack(">IIII", second, 0, 0, 0)
                        echo = struct.pack(">HQ", 0x9000, second)
                        ack = struct.pack(">II", 0x91000000, second)
                        for us, payload, reverse in [(0, data, False), (20, echo, False),
                                                     (8000, ack, True), (20000 * link + 20, echo, True)]:
                            src, dst = (server, sender) if reverse else (sender, server)
                            ports = (5000, 9999) if reverse else (9999, 5000)
                            udp = struct.pack(">HHHH", *ports, len(payload) + 8, 0) + payload
                            ip = struct.pack(">BBHHHBBH4s4s", 69, 0, len(udp) + 20, 0, 0, 64, 17, 0, src, dst)
                            frame = bytes(12) + b"\x08\x00" + ip + udp
                            file.write(struct.pack("<IIII", second, us, len(frame), len(frame)) + frame)
            subprocess.run([sys.executable, Path(__file__).with_name("record.py"), "--pcap", path,
                            "--host", "192.0.2.3", "--port", "5000", "--out", folder,
                            "--link", "wifi,192.0.2.1,10,40,64", "--link", "5g,192.0.2.2,5,12,32"], check=True)
            traces = read_trace(folder / "replay.csv", 4)
            self.assertEqual(traces["wifi"][0].rtt_ms, 20)
            self.assertEqual(traces["5g"][1].rtt_ms, 40)
            with (folder / "observations.csv").open() as file:
                rows = list(csv.DictReader(file))
            self.assertEqual(len(rows), 8)
            self.assertTrue(all(row["acked"] == "1" for row in rows))
