import csv
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import field
from radio import read_trace


class FieldTests(unittest.TestCase):
    def test_paired_timestamps_keep_probe_gaps_and_measured_zero(self):
        pairs = {"5g": [(1000, 6e6), (2000, 0), (2030, 1e6), (5000, 8e6)],
                 "starlink": [(1000, 7e6), (3000, 4e6), (37000, 5e6)]}
        with tempfile.TemporaryDirectory() as temp, patch.object(field, "ROOT", Path(temp)):
            field.route("cell-fade", pairs, 1000, {"5g": 24, "starlink": 57})
            route = read_trace(Path(temp) / "cell-fade.csv", 36)
            self.assertEqual([(x.second, x.up_mbps) for x in route["5g"]], [(0, 6), (1, 0), (4, 8)])
            self.assertEqual([(x.second, x.up_mbps) for x in route["starlink"]], [(0, 7), (2, 4)])
            with (Path(temp) / "cell-fade.observations.csv").open() as file:
                rows = list(csv.DictReader(file))
            self.assertEqual([float(r["observed_unix_ms"]) for r in rows], [1000, 1000, 2000, 3000, 5000])

    def test_latency_uses_prior_sample_and_preserves_subsecond_change(self):
        pairs = {"5g": [(900, 20), (1175, 85)], "starlink": [(980, 57)]}
        with tempfile.TemporaryDirectory() as temp, patch.object(field, "ROOT", Path(temp)):
            field.route("rtt-spike", pairs, 1000, None)
            route = read_trace(Path(temp) / "rtt-spike.csv", 36)
            self.assertEqual([(x.second, x.rtt_ms) for x in route["5g"]], [(0, 20), (0.175, 85)])
            self.assertEqual(route["starlink"][0].up_mbps, 10)

    def test_missing_initial_reading_is_rejected(self):
        with self.assertRaises(ValueError):
            list(field.window({"5g": [(2000, 0)]}, 1000, 36, True))

    def test_changed_download_is_rejected(self):
        with tempfile.TemporaryDirectory() as temp, patch.object(field, "ROOT", Path(temp)):
            def download(command, check):
                Path(command[-2]).write_bytes(b"unexpected response")
            with patch.object(field.subprocess, "run", download), self.assertRaises(ValueError):
                field.fetch("dataset.zip")
            self.assertFalse((Path(temp) / "dataset.zip").exists())
