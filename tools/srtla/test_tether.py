import csv
import io
import tempfile
import unittest
from pathlib import Path

from radio import Sample, Tether, TetherDirection, read_trace
from reconnect import blackouts

ROUTES = Path(__file__).parent / "routes"


def hop(name, rate, rtt, second=0):
    return Sample(second, name, rate, rate, rtt, 0, 0, 0, 1, 64)


class TetherTests(unittest.TestCase):
    def test_cell_and_wifi_are_one_logical_path(self):
        for name, count in (("carriers", 2), ("shared", 2), ("moblink", 3)):
            with self.subTest(route=name):
                paths = read_trace(ROUTES / f"walk-{name}.csv", 24)
                self.assertEqual(len(paths), count)
                self.assertIsInstance(paths["hotspot"], Tether)
                self.assertEqual(blackouts(paths), [(14.3, 15.6)])
                self.assertEqual(max(row.up_mbps for row in paths["phone"]), 10)
                self.assertEqual(max(row.up_mbps for row in paths["hotspot"]), 10)
                if count == 3:
                    self.assertIsInstance(paths["moblink"], Tether)

    def test_local_and_mobile_fail_independently(self):
        tether = read_trace(ROUTES / "walk-carriers.csv", 24)["hotspot"]
        for second, fault in [(7.2, "hotspot.wifi"), (10.9, "hotspot")]:
            for up in (True, False):
                with self.subTest(second=second, up=up):
                    stream = io.StringIO()
                    path = TetherDirection(tether, up, "test", csv.writer(stream))
                    self.assertEqual(path.send(second, 1316)[0], "blackout")
                    rows = list(csv.reader(io.StringIO(stream.getvalue())))
                    self.assertEqual(rows[-1][1], fault)
                    self.assertEqual(rows[0][1], "hotspot.wifi" if up else "hotspot")

    def test_serialization_and_propagation_on_both_hops(self):
        rows = Tether([hop("b.wifi", 8, 10)], [hop("b", 1, 60)])
        path = TetherDirection(rows, True, "test")
        self.assertAlmostEqual(path.send(0, 1000)[1], 0.044)
        drop, delay, wait = path.send(0, 1000)
        self.assertIsNone(drop)
        self.assertAlmostEqual(delay, 0.052)
        self.assertAlmostEqual(wait, 0.008)

    def test_second_hop_evaluates_outage_at_handoff(self):
        rows = Tether([hop("b.wifi", 8, 30)], [hop("b", 10, 40), hop("b", 0, 0, 1)])
        self.assertEqual(TetherDirection(rows, True, "test").send(0.99, 1000)[0], "blackout")
        self.assertIsNone(TetherDirection(rows, False, "test").send(0.99, 1000)[0])

    def test_unpaired_wifi_is_rejected(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "route.csv"
            path.write_text(",".join(Sample.__annotations__) + "\n0,x.wifi,8,8,10,0,0,0,1,80\n")
            with self.assertRaisesRegex(ValueError, "matching cellular"):
                read_trace(path, 24)
