import bisect
import unittest
from dataclasses import replace
from pathlib import Path

from radio import read_trace

ROUTES = Path(__file__).parent / "routes"
TRACES = {"partial-cell.csv": ("wifi", "5g"), "partial-bond.csv": ("wifi", "5g-a", "5g-b")}
GRID = [i / 20 + 0.01 for i in range(400)]


def at(rows, t):
    return rows[bisect.bisect_right([row.second for row in rows], t) - 1]


def total(routes, t):
    return sum(at(rows, t).up_mbps for rows in routes.values())


def phase(row):
    return "out" if not row.up_mbps else "poor" if row.up_mbps < 3 else "good"


def phases(rows):
    names = [phase(row) for row in rows]
    return [name for i, name in enumerate(names) if not i or name != names[i - 1]]


def spans(rows, name):
    edges = [row.second for row in rows[1:]] + [20]
    return [edges[i] - row.second for i, row in enumerate(rows) if phase(row) == name]


class PartialTraceTests(unittest.TestCase):
    def load(self, name):
        return read_trace(ROUTES / name, 20)

    def test_full_range_includes_complete_outage_and_gradual_return(self):
        routes = read_trace(ROUTES / "zero-to-ten.csv", 24)
        changes = sorted({row.second for rows in routes.values() for row in rows})
        self.assertEqual([round(total(routes, t), 2) for t in changes],
                         [10, 8, 6, 4, 2, 0.8, 0.25, 0, 0.4, 1.2, 2, 4, 6, 8, 10])
        self.assertEqual([t for t in changes if not total(routes, t)], [10])
        self.assertEqual(next(t for t in changes if t > 10), 11.5)

    def test_traces_last_exactly_twenty_seconds(self):
        for name, links in TRACES.items():
            with self.subTest(name=name):
                routes = self.load(name)
                self.assertEqual(tuple(routes), links)
                last = max(rows[-1].second for rows in routes.values())
                self.assertLessEqual(last, 15)
                with self.assertRaises(ValueError):
                    read_trace(ROUTES / name, last)

    def test_start_allows_ramp_and_end_is_stable_and_healed(self):
        for name in TRACES:
            with self.subTest(name=name):
                routes = self.load(name)
                for rows in routes.values():
                    self.assertGreaterEqual(rows[1].second, 5)
                    self.assertLessEqual(rows[-1].second, 15)
                    self.assertEqual(replace(rows[-1], second=0), rows[0])
                self.assertGreaterEqual(min(total(routes, t) for t in GRID if t < 5 or t >= 15), 16)

    def test_cellular_drops_returns_weak_improves_fails_and_heals(self):
        for name in TRACES:
            with self.subTest(name=name):
                rows = list(self.load(name).values())[1]
                self.assertEqual(phases(rows), ["good", "poor", "out", "poor", "good",
                                                "poor", "out", "poor", "good"])
                outages = spans(rows, "out")
                self.assertEqual(len(outages), 2)
                self.assertTrue(all(1 <= span <= 3 for span in outages))
                weak = rows[rows.index(next(r for r in rows if not r.up_mbps)) + 1]
                self.assertLess(weak.up_mbps, rows[0].up_mbps / 4)
                self.assertGreater(weak.rtt_ms, 3 * rows[0].rtt_ms)
                self.assertGreater(weak.loss_pct, 10 * rows[0].loss_pct)
                better = next(r for r in rows if r.second > weak.second and phase(r) == "good")
                following = rows[rows.index(better) + 1]
                self.assertLess(following.second - better.second, 2)
                self.assertLess(better.up_mbps, rows[0].up_mbps)
                self.assertGreater(better.up_mbps, weak.up_mbps)

    def test_outages_stay_partial(self):
        for name in TRACES:
            with self.subTest(name=name):
                routes = self.load(name)
                wifi = routes["wifi"]
                self.assertTrue(all(row.up_mbps > 0 for row in wifi))
                live = [sum(at(rows, t).up_mbps > 0 for rows in routes.values()) for t in GRID]
                self.assertGreaterEqual(min(live), len(routes) - 1)

    def test_bond_overlaps_impairments_to_pressure_each_bitrate(self):
        routes = self.load("partial-bond.csv")
        healthy = {name: rows[0].up_mbps for name, rows in routes.items()}
        impaired = [sum(at(rows, t).up_mbps < healthy[name] / 2 for name, rows in routes.items())
                    for t in GRID]
        self.assertEqual(max(impaired), 3)
        self.assertGreaterEqual(sum(count >= 2 for count in impaired) / 20, 5)
        totals = [total(routes, t) for t in GRID]
        self.assertLess(min(totals), 6)
        for low, high in [(6, 8), (8, 10)]:
            self.assertTrue(any(low <= value < high for value in totals))
        self.assertTrue(any(value >= 10 for t, value in zip(GRID, totals) if 10.2 <= t < 11.6))

    def test_samples_are_physically_plausible(self):
        for name in TRACES:
            with self.subTest(name=name):
                for rows in self.load(name).values():
                    baseline = rows[0]
                    for row in rows:
                        if not row.up_mbps:
                            self.assertEqual(row.down_mbps, 0)
                            continue
                        self.assertGreaterEqual(row.down_mbps, 2 * row.up_mbps)
                        self.assertLess(row.jitter_ms, row.rtt_ms / 3)
                        self.assertLessEqual(row.loss_pct, 5)
                        self.assertLessEqual(row.return_loss_pct, row.loss_pct)
                        if row.up_mbps < baseline.up_mbps:
                            self.assertGreater(row.rtt_ms, baseline.rtt_ms)
                            self.assertGreater(row.loss_pct, baseline.loss_pct)
                            self.assertGreaterEqual(row.burst, 2)
                            self.assertLess(row.queue_kb, baseline.queue_kb)


if __name__ == "__main__":
    unittest.main()
