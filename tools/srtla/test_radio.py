import unittest
from dataclasses import replace
from pathlib import Path
from tempfile import TemporaryDirectory

from radio import Direction, Sample, read_trace


class RadioTests(unittest.TestCase):
    base = Sample(0, "wifi", 1, 4, 20, 0, 0, 0, 1, 2)

    def test_fifo_overflow_and_drain(self):
        path = Direction([self.base], True, 1)
        self.assertAlmostEqual(path.send(0, 1000)[1], 0.018)
        self.assertAlmostEqual(path.send(0, 1000)[1], 0.026)
        self.assertEqual(path.send(0, 1000)[0], "overflow")
        self.assertAlmostEqual(path.send(0.008, 1000)[2], 0.008)
        self.assertAlmostEqual(path.send(1, 1000)[2], 0)

    def test_rate_changes_during_serialization(self):
        path = Direction([self.base, replace(self.base, second=0.004, up_mbps=0.5)], True, 1)
        self.assertAlmostEqual(path.send(0, 1000)[1], 0.022)
        self.assertAlmostEqual(path.send(0.005, 1000)[2], 0.007)

    def test_outage_and_return_channel(self):
        rows = [self.base, replace(self.base, second=1, up_mbps=0), replace(self.base, second=2)]
        up = Direction(rows, True, 1)
        down = Direction(rows, False, 2)
        self.assertEqual(up.send(0.997, 1000)[0], "blackout")
        self.assertEqual(up.send(1.5, 1000)[0], "blackout")
        self.assertAlmostEqual(down.send(1.5, 1000)[1], 0.012)
        self.assertAlmostEqual(up.send(2, 1000)[1], 0.018)

    def test_bursts_repeat_and_consume_airtime(self):
        profile = replace(self.base, loss_pct=10, burst=5, jitter_ms=8)
        def run():
            up = Direction([profile], True, 7)
            return [up.send(i / 100, 1000) for i in range(5000)]
        samples = run()
        self.assertEqual(samples, run())
        lost = [i for i, (reason, _, _) in enumerate(samples) if reason == "lost"]
        self.assertTrue(250 < len(lost) < 750)
        self.assertGreater(sum(b == a + 1 for a, b in zip(lost, lost[1:])), len(lost) // 2)
        bad = Direction([replace(self.base, loss_pct=100)], True, 2)
        self.assertEqual(bad.send(0, 1000)[0], "lost")
        self.assertAlmostEqual(bad.send(0, 1000)[2], 0.008)

    def test_trace_validation(self):
        with TemporaryDirectory() as folder:
            path = Path(folder) / "trace.csv"
            header = ",".join(Sample.__annotations__) + "\n"
            rows = "0,wifi,1,1,20,1,0,0,1,32\n0,5g,5,10,40,4,0,0,1,64\n"
            path.write_text(header + rows)
            self.assertEqual(list(read_trace(path, 10)), ["wifi", "5g"])
            for extra in ["0,wifi,1,1,20,1,0,0,1,32", "1,5g,nan,1,20,1,0,0,1,32",
                          "10,5g,1,1,20,1,0,0,1,32", "2,5g,1,1,20,1,110,0,1,32"]:
                path.write_text(header + rows + extra)
                with self.assertRaises(ValueError):
                    read_trace(path, 10)


if __name__ == "__main__":
    unittest.main()
