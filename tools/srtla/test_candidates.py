import json
import tempfile
import unittest
from pathlib import Path

from candidates import arguments, interaction, plan, validation
from score_candidates import collect, score


class CandidateTests(unittest.TestCase):
    def test_matched_arms_share_receiver_trace_and_reference(self):
        for suite, count in (("handshake", 48), ("group", 36), ("rtt", 45), ("pacing", 72)):
            for design, expected in ((plan, count), (validation, 12)):
                cases = list(design(suite))
                self.assertEqual(len(set(cases)), expected)
                settings = {}
                for case in cases:
                    args = arguments(suite, case, Path("root"), Path("test.mkv"), Path("bin"))
                    conditions = tuple(args[args.index(key) + 1] for key in
                                       ("--receiver", "--reference", "--trace", "--seed", "--latency", "--video-kbps"))
                    self.assertEqual(settings.setdefault(case[:-1], conditions), conditions)

    def test_rtt_retry_pairs_differ_only_in_handshake_policy(self):
        cases = list(interaction())
        self.assertEqual(len(set(cases)), 24)
        for retried, control in zip(cases[::2], cases[1::2]):
            first = arguments("rtt", retried, Path("."), "test.mkv", "bin")
            second = arguments("rtt", control, Path("."), "test.mkv", "bin")
            self.assertEqual(first, second + ["--retry-handshake"])

    def test_both_phases_are_dropped_once(self):
        case = next(c for c in validation("handshake") if c[0] == "both-phases" and c[-1] == "retry")
        args = arguments("handshake", case, Path("."), "test.mkv", "bin")
        self.assertEqual([args[i + 1] for i, opt in enumerate(args) if opt == "--drop-setup"],
                         ["induction-reply", "conclusion-reply"])
        self.assertIn("--retry-handshake", args)

    def test_incomplete_design_cannot_be_scored(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "plan.json").write_text(json.dumps(dict(suite="pacing", cases=list(plan("pacing"))[:-1])))
            with self.assertRaisesRegex(ValueError, "Incomplete"):
                collect(root)

    def test_no_media_does_not_count_as_fast_recovery(self):
        case = ("twice", "patched", 1901, 2000, 4500, "control")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            folder = root / "-".join(map(str, case))
            attempt = folder / "attempt-1"
            attempt.mkdir(parents=True)
            data = dict(attempts=[dict(folder="attempt-1", status="disconnected")],
                        receiver="patched", seed=1901, latency_ms=2000, video_kbps=4500,
                        pending_drops=[], expire_group=None, expire_link=None, abr="fixed", mode="classic",
                        adaptive_registration=False, retry_handshake=False, recover_group=False,
                        smart_reconnect=False, keyframe_pacing=False, pace_bursts=False, source_sha256="identity",
                        recovered=False, verified_s=0, longest_unverified_s=14)
            (folder / "recovery.json").write_text(json.dumps(data))
            with self.assertRaisesRegex(ValueError, "wrong setup losses"):
                score(root, "handshake", case)
            (attempt / "setup.csv").write_text("message,drop\n" + "conclusion-reply,injected\n" * 2)
            result = score(root, "handshake", case)
            self.assertIsNone(result["first"])
            self.assertIsNone(result["target"])
            self.assertFalse(result["recovered"])
            self.assertEqual(result["gap"], 14)
