import json
import tempfile
import unittest
from pathlib import Path

from candidates import arguments, interaction, plan, validation
from field_cases import SETUP_LOSSES, combined_cases, field_cases, rate_cases, safeguard_cases, write_profiles
from radio import read_trace
from reconnect import receiver_returns
from score_candidates import collect, guard_history, score


class CandidateTests(unittest.TestCase):
    def test_guard_history_includes_disconnected_attempt(self):
        with tempfile.TemporaryDirectory() as temp:
            folder = Path(temp)
            (folder / "stream.log").write_text("Fight guard revoked tick=0\nFight guard revoked tick=14\n")
            attempts = [dict(folder=".", status="disconnected"),
                        dict(status="drained", controller_stats=dict(guardApplied=1, guardRevokedTick=0))]
            self.assertEqual(guard_history(folder, attempts), (2, 14))

    def test_safeguard_seed_can_be_held_constant_across_latency(self):
        cases = list(safeguard_cases("pacing", seed=2201))
        self.assertEqual({case[2] for case in cases}, {2201})
        self.assertEqual({case[3] for case in cases}, {1000, 2000, 3000})

    def test_walk_compares_three_policies_with_each_bitrate_controller(self):
        cases = list(safeguard_cases("pacing", seed=2201, adaptive_walk=True))
        self.assertEqual(len(set(cases)), 18)
        for case in cases:
            args = arguments("pacing", case, Path("root"), Path("test.mkv"), Path("bin"))
            self.assertTrue(args[args.index("--trace") + 1].endswith("walk-carriers.csv"))
            self.assertEqual(args[args.index("--abr") + 1], "fight" if case[-1].startswith("fight") else "fixed")
            self.assertEqual("--pace-bursts" in args, case[-1].endswith(("paced", "conditional")))
            self.assertEqual("--conditional-pacing" in args, case[-1].endswith("conditional"))

    def test_safeguards_keep_the_ceiling_and_path_matched(self):
        for suite, combined, count in (("rtt", False, 54), ("pacing", False, 27), ("rtt", True, 36)):
            cases = list(safeguard_cases(suite, combined))
            self.assertEqual(len(set(cases)), count)
            routes = {}
            for case in cases:
                args = arguments(suite, case, Path("root"), Path("test.mkv"), Path("bin"))
                self.assertEqual(args[args.index("--video-kbps") + 1], "10000")
                route = args[args.index("--trace") + 1]
                self.assertEqual(routes.setdefault(case[:-1], route), route)
                arm = case[-1]
                self.assertEqual("--expire-group" in args, combined)
                self.assertEqual("--conditional-pacing" in args, arm.endswith("conditional"))
                self.assertEqual("--pace-bursts" in args, arm.endswith(("conditional", "paced")))
                self.assertEqual(args[args.index("--abr") + 1],
                                 arm.removesuffix("-conditional").removesuffix("-paced") if suite == "rtt" else "fixed")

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
            data["attempts"][0]["first_encoded_frame"] = 0
            data["video_encoder"] = "videotoolbox"
            (folder / "recovery.json").write_text(json.dumps(data))
            (attempt / "stream.log").write_text("Encoder: x264")
            with self.assertRaisesRegex(ValueError, "hardware encoder unverified"):
                score(root, "handshake", case)

    def test_field_pairs_replay_the_same_trace_and_all_faults(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for suite, count in (("handshake", 16), ("group", 18), ("rtt", 36), ("pacing", 36)):
                cases = list(field_cases(suite))
                self.assertEqual(len(set(cases)), count)
                write_profiles(root, cases)
                for case in cases:
                    args = arguments(suite, case, root, "test.mkv", "bin")
                    event = case[0]
                    if event == "repeat":
                        self.assertEqual([args[i + 1] for i, key in enumerate(args) if key == "--expire-group"],
                                         ["3.5", "15.5"])
                    if suite in ("rtt", "group"):
                        links = read_trace(Path(args[args.index("--trace") + 1]), int(args[args.index("--seconds") + 1]))
                        self.assertEqual(list(links), ["wifi", "5g-a", "5g-b"])
                    if suite == "handshake":
                        self.assertEqual([args[i + 1] for i, key in enumerate(args) if key == "--drop-setup"],
                                         SETUP_LOSSES[event])
                        self.assertEqual(args[args.index("--seconds") + 1], "24")

    def test_combined_sweep_is_a_matched_factorial(self):
        cases = list(combined_cases())
        self.assertEqual(len(set(cases)), 24)
        settings = {}
        for case in cases:
            args = arguments("rtt", case, Path("."), "test.mkv", "bin")
            self.assertIn("--retry-handshake", args)
            self.assertIn("--recover-group", args)
            self.assertIn("--smart-reconnect", args)
            self.assertEqual("--pace-bursts" in args, case[-1].endswith("-paced"))
            self.assertEqual(args.pop(args.index("--abr") + 1), case[-1].removesuffix("-paced"))
            args = [arg for arg in args if arg not in ("--keyframe-pacing", "--pace-bursts")]
            self.assertEqual(settings.setdefault(case[:-1], args), args)

    def test_repeated_restarts_cannot_share_a_single_verified_return(self):
        events = [dict(fired=1), dict(fired=3)]
        frames = {f: f / 30 + 2 for f in range(90, 150)}
        results = receiver_returns(events, [frames], 5)
        self.assertEqual([r["delay_s"] for r in results], [None, 2])
        frames.update({f: f / 30 + 2 for f in range(61, 90)})
        self.assertIsNone(receiver_returns(events, [frames], 5)[0]["av_s"])
        frames[60] = 4
        self.assertEqual(receiver_returns(events, [frames], 5)[0]["delay_s"], 3)

    def test_rate_sweep_keeps_all_three_arms_and_the_10_mbps_target(self):
        cases = list(rate_cases())
        self.assertEqual(len(set(cases)), 18)
        for case in cases:
            args = arguments("pacing", case, Path("."), "test.mkv", "bin")
            self.assertEqual(args[args.index("--video-kbps") + 1], "10000")
            self.assertEqual("--pacing-rate" in args, case[-1] != "paced")
            self.assertEqual("--pacing-hold-ms" in args, case[-1] == "extended")
            if case[-1] == "extended":
                self.assertEqual(args[args.index("--pacing-hold-ms") + 1], "500")

    def test_event_subset_cannot_omit_a_pacing_arm(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cases = [case for case in rate_cases() if case[0] == "walk"]
            manifest = dict(suite="pacing", rate_sweep=True, event="walk", cases=cases[:-1])
            (root / "plan.json").write_text(json.dumps(manifest))
            with self.assertRaisesRegex(ValueError, "Incomplete"):
                collect(root)
