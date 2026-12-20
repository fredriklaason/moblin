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
        if event == "delayed":
            trace = HERE / "routes/latency-high.csv"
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
        if event == "partial":
            options.extend(["--expire-link", "wifi"])
        if arm in ("detect", "both"):
            options.append("--recover-group")
        if arm in ("probe", "both"):
            options.append("--smart-reconnect")
    if suite == "pacing":
        trace = {"shallow": HERE / "routes/steady-hotspot.csv", "deep": root / "deep.csv",
                 "walk": HERE / "routes/walk-carriers.csv"}[event]
        if arm == "paced":
            options.extend(["--keyframe-pacing", "--pace-bursts"])
    if suite == "rtt":
        abr = arm
        if event.endswith("-retry"):
            options.append("--retry-handshake")
            event = event.removesuffix("-retry")
        if event in ("high", "squeeze", "mixed"):
            trace = HERE / f"routes/latency-{event}.csv"
        if event == "slowstart":
            options.extend(["--drop-setup", "induction", "--retry-handshake"])
    return list(map(str, [sys.executable, HERE / "harness.py", "--reuse-build", binary, "--reconnect",
                          "--trace", trace, "--seconds", duration(suite), "--seed", seed,
                          "--receiver", receiver, "--abr", abr, "--latency", latency, "--mode", mode,
                          "--reference", reference, "--keyframe-seconds", 2, "--video-kbps", rate, *options]))


def duration(suite):
    return {"handshake": 14, "group": 17, "pacing": 24, "rtt": 14}[suite]


def run(root, suite, case, reference, binary):
    folder = root / "-".join(map(str, case))
    folder.mkdir()
    cmd = arguments(suite, case, root, reference, binary) + ["--out", str(folder)]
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
    subset.add_argument("--interaction", action="store_true")
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--reference", type=Path, required=True)
    parser.add_argument("--binary", type=Path, default=HERE / ".build/release/Harness")
    parser.add_argument("--jobs", type=int, default=1)
    args = parser.parse_args()
    root = args.out.resolve()
    reference = args.reference.resolve(strict=True)
    cases = list(validation(args.suite) if args.validation else plan(args.suite))
    if args.interaction:
        if args.suite != "rtt":
            parser.error("--interaction requires rtt")
        cases = list(interaction())
    random.Random(18).shuffle(cases)
    binary = args.binary.resolve(strict=True)
    binaries = [binary, *(HERE / ".build" / name for name in ("encode", "peers/belabox", "peers/patched"))]
    digests = {path.name: hashlib.sha256(path.read_bytes()).hexdigest() for path in binaries}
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
    manifest = dict(suite=args.suite, validation=args.validation, interaction=args.interaction,
                    binaries=digests, cases=cases)
    (root / "plan.json").write_text(json.dumps(manifest, indent=2))
    with ThreadPoolExecutor(args.jobs) as pool:
        jobs = []
        for i, case in enumerate(cases):
            jobs.append(pool.submit(run, root, args.suite, case, reference, binary))
            if i < args.jobs - 1:
                time.sleep(0.6)
        for job in jobs:
            job.result()


if __name__ == "__main__":
    main()
