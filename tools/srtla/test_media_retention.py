import argparse
import json
import os
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import evidence_handshake
import media_retention as media


class RetentionTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        index = patch.object(media, "INDEX", self.root / "index")
        index.start()
        self.addCleanup(index.stop)
        self.parser = argparse.ArgumentParser()
        media.add_media_options(self.parser)

    def options(self, name, *flags):
        args = self.parser.parse_args(flags)
        args.out = self.root / name
        args.abr = None
        args.reconnect = False
        args.reference = None
        return args

    def capture(self, name, passed=True, *flags):
        args = self.options(name, *flags)
        folder = args.out / "clean"
        folder.mkdir(parents=True)
        (args.out / "source.ts").write_bytes(b"source")
        (folder / "received.ts").write_bytes(b"media")
        (args.out / "report.json").write_text("{}")
        with media.media_session(args):
            media.record_media(args, dict(results=[dict(scenario="clean", passed=passed)]))
        return args.out

    def test_oldest_first_preserves_reports_unrelated_files_and_legacy_runs(self):
        legacy = self.root / "legacy"
        legacy.mkdir()
        (legacy / "source.ts").write_bytes(b"original")
        old = self.capture("old")
        (old / "clean/encoded.ts").write_bytes(b"unrelated")
        (old / "other.ts").write_bytes(b"other")
        for receipt in media.INDEX.glob("*.json"):
            os.utime(receipt, (1000, 1000))
        new = self.capture("new")
        media.prune_media(11, 11, set())
        self.assertFalse((old / "source.ts").exists())
        self.assertFalse((old / "clean/received.ts").exists())
        self.assertTrue((old / "report.json").exists())
        self.assertTrue((old / "clean/encoded.ts").exists())
        self.assertTrue((old / "other.ts").exists())
        self.assertTrue((new / "source.ts").exists())
        self.assertTrue((legacy / "source.ts").exists())

    def test_pin_and_inputs_survive_pressure(self):
        pinned = self.capture("pinned", True, "--keep-media")
        marked = self.capture("marked")
        (marked / ".keep-media").touch()
        used = self.capture("used")
        media.prune_media(1, 1, {used / "source.ts"})
        for root in (pinned, marked, used):
            self.assertTrue((root / "source.ts").exists())
            self.assertTrue((root / "clean/received.ts").exists())

    def test_reconnect_cleans_multiple_attempts_without_touching_reference(self):
        args = self.options("recovery")
        args.abr = "fight"
        args.reconnect = True
        args.reference = args.out / "reference.mkv"
        attempts = []
        for number, status in enumerate(["disconnected", "drained"], 1):
            folder = args.out / f"attempt-{number}"
            folder.mkdir(parents=True)
            attempts.append(dict(folder=folder.name, status=status))
            for name in ("received.ts", "encoded.ts", "arrivals.csv"):
                (folder / name).write_bytes(b"data")
        args.reference.write_bytes(b"original")
        with media.media_session(args):
            media.record_media(args, dict(attempts=attempts, recovered=True))
        media.prune_media(1, 1, set())
        self.assertFalse(list(args.out.rglob("*.ts")))
        self.assertEqual(len(list(args.out.rglob("arrivals.csv"))), 2)
        self.assertEqual(args.reference.read_bytes(), b"original")

    def test_missed_checks_keep_newest_and_never_retire_errors(self):
        old = self.capture("old", False)
        for receipt in media.INDEX.glob("*.json"):
            os.utime(receipt, (1000, 1000))
        newest = self.capture("newest", False)
        broken = self.options("broken")
        broken.out.mkdir()
        (broken.out / "source.ts").write_bytes(b"debug")
        with media.media_session(broken):
            media.record_media(broken, dict(results=[dict(scenario="clean", passed=False, error="failed")]))
        media.prune_media(1, 1, set())
        self.assertFalse((old / "source.ts").exists())
        self.assertTrue((newest / "source.ts").exists())
        self.assertTrue((broken.out / "source.ts").exists())

    def test_replaced_modified_and_linked_media_are_skipped(self):
        root = self.capture("replaced")
        (root / "source.ts").write_bytes(b"new")
        replacement = root / "clean/received.ts"
        replacement.unlink()
        replacement.write_bytes(b"media")
        link = self.capture("linked")
        (link / "clean").rename(link / "moved")
        (link / "clean").symlink_to(link / "moved", target_is_directory=True)
        (link / "source.ts").unlink()
        (link / "source.ts").symlink_to(root / "source.ts")
        media.prune_media(1, 1, set())
        self.assertEqual((root / "source.ts").read_bytes(), b"new")
        self.assertEqual(replacement.read_bytes(), b"media")
        self.assertTrue((link / "source.ts").is_symlink())
        self.assertEqual((link / "moved/received.ts").read_bytes(), b"media")

    def test_recovery_analysis_error_is_never_indexed(self):
        args = self.options("partial")
        args.abr = "fixed"
        args.reconnect = True
        folder = args.out / "attempt-1"
        folder.mkdir(parents=True)
        (folder / "encoded.ts").write_bytes(b"partial")
        attempt = dict(folder=folder.name, status="disconnected", analysis_error="incomplete audio")
        with media.media_session(args):
            media.record_media(args, dict(attempts=[attempt], recovered=False))
        self.assertFalse(list(media.INDEX.glob("*.json")))
        self.assertTrue((folder / "encoded.ts").exists())

    def test_batch_defers_cleanup_until_last_reader_finishes(self):
        args = self.options("batch", "--media-budget-mib", "1")
        with media.media_session(args):
            with media.media_session(args):
                args.out.mkdir()
                with (args.out / "source.ts").open("wb") as file:
                    file.truncate(2**21)
                media.record_media(args, dict(results=[dict(scenario="clean", passed=True)]))
            self.assertTrue((args.out / "source.ts").exists())
        self.assertFalse((args.out / "source.ts").exists())

    def test_invalid_receipts_cannot_target_unrelated_files(self):
        media.INDEX.mkdir()
        original = self.root / "outside.ts"
        original.write_bytes(b"original")
        files = {name: media.identity(original) for name in ["../outside.ts", str(original), "outside.ts"]}
        (media.INDEX / "invalid.json").write_text(json.dumps(dict(root=str(self.root), files=files, passed=True)))
        media.prune_media(1, 1, set())
        self.assertEqual(original.read_bytes(), b"original")

    def test_interrupted_render_removes_scratch_unless_requested(self):
        runs = self.root / "runs"
        runs.mkdir()
        (runs / "branch-results.csv").write_text("run\n" + "test\n" * 36)
        for keep in (False, True):
            out = self.root / str(keep)
            argv = ["evidence_handshake.py", "--runs", str(runs), "--out", str(out)]
            if keep:
                argv.append("--keep")
            fonts = patch.multiple(evidence_handshake, BOLD=__file__, REGULAR=__file__, MONO=__file__)
            with fonts, patch("sys.argv", argv), patch.object(evidence_handshake, "render", side_effect=KeyboardInterrupt):
                with self.assertRaises(KeyboardInterrupt):
                    evidence_handshake.main()
            self.assertEqual(len(list(out.glob("frames-*"))), int(keep))
