import argparse
import csv
import hashlib
import json
import random
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from field_cases import GROUP_PROFILES, RTT_PROFILES, SETUP_LOSSES, combined_cases, field_cases, rate_cases, safeguard_cases, write_profiles
from media_retention import add_media_options, media_session

HERE = Path(__file__).resolve().parent
FLIGHTS = ("induction", "induction-reply", "conclusion", "conclusion-reply")


def plan(suite):
    if suite == "handshake":
        for receiver in ("belabox-patched", "patched"):
            for seed in (1801, 1802):
                for flight in (*FLIGHTS, "clean", "delayed"):
                    for arm in ("control", "retry"):
                        yield flight, receiver, seed, 1000, 4500, arm
    if suite == "group":
        for seed, latency in ((1811, 1000), (1812, 2000), (1813, 3000)):
            for event in ("restart", "partial", "clean"):
                for arm in ("control", "detect", "probe", "both"):
                    yield event, "belabox-patched", seed, latency, 4500, arm
    if suite == "pacing":
        for latency in (1000, 2000, 3000):
            for rate in (4500, 6000, 8000, 10000):
                for event in ("shallow", "deep", "walk"):
                    for arm in ("control", "paced"):
                        yield event, "belabox-patched", 1820 + latency // 1000, latency, rate, arm
    if suite == "rtt":
        for seed, latency in ((1831, 1000), (1832, 2000), (1833, 3000)):
            for event in ("clean", "high", "squeeze", "mixed", "slowstart"):
                for arm in ("fight", "calibrated", "seeded"):
                    yield event, "belabox-patched", seed, latency, 4500, arm


def validation(suite):
    if suite == "handshake":
        for receiver in ("belabox-patched", "patched"):
            for event in ("delayed", "twice", "both-phases"):
                for arm in ("control", "retry"):
                    yield event, receiver, 1901, 2000, 4500, arm
    if suite == "group":
        for event in ("partial", "restart"):
            for latency in (1000, 2000, 3000):
                for arm in ("control", "both"):
                    yield event, "belabox-patched", 1910 + latency // 1000, latency, 4500, arm
    if suite == "rtt":
        for event in ("high", "slowstart", "squeeze"):
            for seed in (1931, 1932):
                for arm in ("fight", "calibrated"):
                    yield event, "belabox-patched", seed, 2000, 4500, arm
    if suite == "pacing":
        for event in ("shallow", "deep", "walk"):
            for rate in (8000, 10000):
                for arm in ("control", "paced"):
                    yield event, "belabox-patched", 1921, 2000, rate, arm


def interaction():
    for event in ("high", "squeeze"):
        for seed in (1941, 1942, 1943):
            for arm in ("fight", "calibrated"):
                yield event + "-retry", "belabox-patched", seed, 2000, 4500, arm
                yield event, "belabox-patched", seed, 2000, 4500, arm


def arguments(suite, case, root, reference, binary):
    event, receiver, seed, latency, rate, arm = case
    trace = root / "clean.csv"
    mode = "classic" if suite == "handshake" else "retry"
    options = []
    abr = "fixed"
    if suite == "handshake":
        if event == "delayed" or event.startswith("slow-"):
            trace = HERE / "routes/latency-high.csv"
        for loss in SETUP_LOSSES.get(event, []):
            options.extend(["--drop-setup", loss])
        if event in FLIGHTS:
            options.extend(["--drop-setup", event])
        if event == "twice":
            options.extend(["--drop-setup", "conclusion-reply", "--drop-setup", "conclusion-reply"])
        if event == "both-phases":
            options.extend(["--drop-setup", "induction-reply", "--drop-setup", "conclusion-reply"])
        if arm == "retry":
            options.append("--retry-handshake")
    else:
        options.append("--adaptive-registration")
    if suite == "group":
        if event != "clean":
            options.extend(["--expire-group", 3.5])
        if event in GROUP_PROFILES:
            trace = root / f"{event}.csv"
        if event == "repeat":
            options.extend(["--expire-group", 15.5])
        if event in ("partial", "split"):
            options.extend(["--expire-link", "wifi"])
        if arm in ("detect", "both"):
            options.append("--recover-group")
        if arm in ("probe", "both"):
            options.append("--smart-reconnect")
    if suite == "pacing":
        trace = {"shallow": HERE / "routes/steady-hotspot.csv", "deep": root / "deep.csv",
                 "walk": HERE / "routes/walk-carriers.csv"}[event]
        if arm.startswith("fight"):
            abr = "fight"
        if arm in ("paced", "drain", "longer", "slower", "extended", "fight-paced"):
            options.extend(["--keyframe-pacing", "--pace-bursts"])
        if arm in ("extended", "slower"):
            options.extend(["--pacing-rate", 1.2])
        if arm == "extended":
            options.extend(["--pacing-hold-ms", 500])
        if arm == "drain":
            options.extend(["--pacing-hold-ms", 100, "--deadline-drain"])
        if arm == "longer":
            options.extend(["--pacing-hold-ms", 300])
    if suite == "rtt":
        abr = arm.removesuffix("-paced").removesuffix("-conditional")
        if event.endswith("-restart"):
            trace = root / (event.removesuffix("-restart") + ".csv")
            options.extend(["--retry-handshake", "--drop-setup", "conclusion-reply",
                            "--expire-group", 11, "--recover-group", "--smart-reconnect"])
            if arm.endswith("-paced"):
                options.extend(["--keyframe-pacing", "--pace-bursts"])
        if event in RTT_PROFILES:
            trace = root / f"{event}.csv"
            options.append("--retry-handshake")
        if event.endswith("-retry"):
            options.append("--retry-handshake")
            event = event.removesuffix("-retry")
        if event in ("high", "squeeze", "mixed"):
            trace = HERE / f"routes/latency-{event}.csv"
        if event == "slowstart":
            options.extend(["--drop-setup", "induction", "--retry-handshake"])
    if arm == "conditional" or arm.endswith("-conditional"):
        options.extend(["--keyframe-pacing", "--pace-bursts", "--conditional-pacing"])
    extended = event in GROUP_PROFILES or event in SETUP_LOSSES or event.endswith("-restart")
    return list(map(str, [sys.executable, HERE / "harness.py", "--reuse-build", binary, "--reconnect",
                          "--trace", trace, "--seconds", 24 if extended else duration(suite), "--seed", seed,
                          "--receiver", receiver, "--abr", abr, "--latency", latency, "--mode", mode,
                          "--reference", reference, "--keyframe-seconds", 2, "--video-kbps", rate, *options]))


def duration(suite):
    return {"handshake": 14, "group": 17, "pacing": 24, "rtt": 14}[suite]


def run(root, suite, case, reference, binary, encoder, encoder_binary, swift_reconnect, keep_media):
    folder = root / "-".join(map(str, case))
    folder.mkdir()
    cmd = arguments(suite, case, root, reference, binary) + ["--out", str(folder)]
    cmd += ["--video-encoder", encoder, "--encoder-binary", str(encoder_binary)]
    if swift_reconnect and "--smart-reconnect" in cmd:
        cmd.append("--swift-reconnect")
    if keep_media:
        cmd.append("--keep-media")
    (folder / "command.json").write_text(json.dumps(cmd))
    with (folder / "run.log").open("w") as log:
        proc = subprocess.run(cmd, cwd=HERE, stdout=log, stderr=subprocess.STDOUT)
    if not (folder / "recovery.json").exists():
        raise RuntimeError(f"{folder.name}: {(folder / 'run.log').read_text()[-500:]}")
    print(folder.name, proc.returncode, flush=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("suite", choices=["handshake", "group", "rtt", "pacing"])
    subset = parser.add_mutually_exclusive_group()
    subset.add_argument("--validation", action="store_true")
    subset.add_argument("--field", action="store_true")
    subset.add_argument("--rate-sweep", action="store_true")
    subset.add_argument("--combined", action="store_true")
    subset.add_argument("--adaptive-walk", action="store_true", help="Compare fixed and Fight pacing on the walk")
    subset.add_argument("--interaction", action="store_true")
    parser.add_argument("--safeguards", action="store_true")
    parser.add_argument("--shared-seed", type=int, help="Reuse a radio seed at every latency with --safeguards")
    parser.add_argument("--event", help="Run every arm of one event in the selected design")
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--reference", type=Path, required=True)
    parser.add_argument("--binary", type=Path, default=HERE / ".build/release/Harness")
    parser.add_argument("--control-binary", type=Path, help="Use a separate sender for handshake controls")
    parser.add_argument("--swift-reconnect", action="store_true")
    parser.add_argument("--video-encoder", choices=("x264", "videotoolbox"), default="x264")
    parser.add_argument("--encoder-binary", type=Path, default=HERE / ".build/encode")
    parser.add_argument("--jobs", type=int, default=1)
    add_media_options(parser)
    args = parser.parse_args()
    if args.combined:
        if args.suite != "rtt":
            parser.error("--combined requires rtt")
        args.swift_reconnect = True
    elif args.swift_reconnect and args.suite != "group":
        parser.error("--swift-reconnect requires group")
    if args.control_binary and args.suite != "handshake":
        parser.error("--control-binary requires handshake")
    root = args.out.resolve()
    reference = args.reference.resolve(strict=True)
    cases = list(validation(args.suite) if args.validation else plan(args.suite))
    if args.rate_sweep:
        if args.suite != "pacing":
            parser.error("--rate-sweep requires pacing")
        cases = list(rate_cases())
    if args.combined:
        cases = list(combined_cases())
    if args.interaction:
        if args.suite != "rtt":
            parser.error("--interaction requires rtt")
        cases = list(interaction())
    if args.field:
        cases = list(field_cases(args.suite))
        if not cases:
            parser.error("No field scenarios for this suite")
    if args.adaptive_walk and (not args.safeguards or args.suite != "pacing"):
        parser.error("--adaptive-walk requires pacing --safeguards")
    if args.shared_seed is not None and not args.safeguards:
        parser.error("--shared-seed requires --safeguards")
    if args.safeguards:
        if args.suite not in ("pacing", "rtt") or args.field or args.rate_sweep or args.validation or args.interaction:
            parser.error("--safeguards requires pacing, rtt or rtt --combined")
        cases = list(safeguard_cases(args.suite, args.combined, args.shared_seed, args.adaptive_walk))
    if args.event:
        cases = [case for case in cases if case[0] == args.event]
        if not cases:
            parser.error("Unknown event for this design")
    random.Random(18).shuffle(cases)
    binary = args.binary.resolve(strict=True)
    control = args.control_binary.resolve(strict=True) if args.control_binary else binary
    encoder_binary = args.encoder_binary.resolve(strict=True)
    binaries = dict(candidate=binary, control=control, encoder=encoder_binary,
                    belabox=HERE / ".build/peers/belabox", patched=HERE / ".build/peers/patched")
    digests = {role: hashlib.sha256(path.read_bytes()).hexdigest() for role, path in binaries.items()}
    if args.jobs < 1:
        parser.error("--jobs must be positive")
    root.mkdir(parents=True)
    with (HERE / "routes/dead-zone.csv").open() as source, (root / "clean.csv").open("w") as clean:
        rows = csv.DictReader(source)
        writer = csv.DictWriter(clean, fieldnames=rows.fieldnames)
        writer.writeheader()
        writer.writerows(row for row in rows if float(row["second"]) == 0)
    with (HERE / "routes/steady-hotspot.csv").open() as source, (root / "deep.csv").open("w") as deep:
        rows = csv.DictReader(source)
        writer = csv.DictWriter(deep, fieldnames=rows.fieldnames)
        writer.writeheader()
        writer.writerows(dict(row, queue_kb=512) for row in rows)
    if args.field or args.combined or args.safeguards:
        write_profiles(root, cases)
    manifest = dict(suite=args.suite, safeguards=args.safeguards, shared_seed=args.shared_seed,
                    adaptive_walk=args.adaptive_walk, event=args.event, rate_sweep=args.rate_sweep, combined=args.combined,
                    field=args.field, validation=args.validation, interaction=args.interaction,
                    binaries=digests, cases=cases, swift_reconnect=args.swift_reconnect, video_encoder=args.video_encoder)
    (root / "plan.json").write_text(json.dumps(manifest, indent=2))
    with media_session(args), ThreadPoolExecutor(args.jobs) as pool:
        jobs = []
        for i, case in enumerate(cases):
            sender = control if case[-1] == "control" else binary
            jobs.append(pool.submit(run, root, args.suite, case, reference, sender,
                                    args.video_encoder, encoder_binary, args.swift_reconnect, args.keep_media))
            if i < args.jobs - 1:
                time.sleep(0.6)
        for job in jobs:
            job.result()


if __name__ == "__main__":
    main()
