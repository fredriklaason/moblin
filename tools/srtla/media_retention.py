import argparse
import fcntl
import json
import os
import re
import stat
import sys
import tempfile
from contextlib import contextmanager
from pathlib import Path


INDEX = Path(__file__).resolve().parent / ".build" / "media-retention"
MEDIA = re.compile(r"reference\.mkv|source\.ts|(?:[a-z]+|attempt-[1-9][0-9]*)/(?:encoded|received)\.ts")


def media_budget(value):
    mib = int(value)
    if mib < 1:
        raise argparse.ArgumentTypeError("Media budgets must be positive")
    return mib


def add_media_options(parser):
    parser.add_argument("--keep-media", action="store_true", help="Keep this run's raw media outside automatic cleanup")
    parser.add_argument("--media-budget-mib", type=media_budget, default=8192,
                        help="Checkout-wide budget for successful runs, oldest first (default 8192 MiB)")
    parser.add_argument("--failed-media-budget-mib", type=media_budget, default=4096,
                        help="Budget for completed runs that missed checks, newest always retained (default 4096 MiB)")


def identity(path):
    try:
        info = path.lstat()
    except FileNotFoundError:
        return None
    if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or path.resolve() != path:
        return None
    return [info.st_dev, info.st_ino, info.st_mtime_ns, info.st_ctime_ns, info.st_size]


def record_media(args, report):
    if args.keep_media:
        return
    if args.reconnect:
        attempts = report["attempts"]
        if any("analysis_error" in a or a["status"] == "error" for a in attempts):
            return
        passed = report["recovered"]
        folders = [a["folder"] for a in attempts]
    else:
        results = report["results"]
        if not results or any("error" in r or "quality_error" in r for r in results):
            return
        passed = all(r["passed"] for r in results)
        folders = [r["scenario"] for r in results]
    root = args.out.resolve()
    names = [f"{folder}/received.ts" for folder in folders]
    if args.abr:
        names.extend(f"{folder}/encoded.ts" for folder in folders)
    if not args.reference:
        names.append("reference.mkv" if args.abr else "source.ts")
    try:
        files = {name: stamp for name in names if MEDIA.fullmatch(name) and (stamp := identity(root / name))}
        if any(stamp[-1] for stamp in files.values()):
            with tempfile.NamedTemporaryFile(mode="w", dir=INDEX, delete=False) as receipt:
                json.dump({"root": str(root), "files": files, "passed": passed}, receipt)
            os.replace(receipt.name, receipt.name + ".json")
    except OSError as exc:
        print(f"Keeping media in {root} because indexing failed ({exc})", file=sys.stderr)


def prune_media(budget, failed_budget, inputs):
    pending = {True: [], False: []}
    for receipt in INDEX.glob("*.json"):
        if receipt.is_symlink():
            continue
        try:
            entry = json.loads(receipt.read_text())
            root = Path(entry["root"])
            files = entry["files"]
            if not isinstance(entry["passed"], bool) or not isinstance(files, dict):
                continue
            if not root.is_absolute() or root.resolve() != root:
                continue
            if (root / ".keep-media").exists():
                receipt.unlink()
                continue
            matches = []
            for name, saved in files.items():
                if not MEDIA.fullmatch(name):
                    continue
                path = root / name
                if saved and identity(path) == saved:
                    matches.append((path, saved))
            if not any(stamp[-1] for _, stamp in matches):
                receipt.unlink()
            elif not any(path in inputs for path, _ in matches):
                pending[entry["passed"]].append((receipt.stat().st_mtime_ns, receipt, matches))
        except (OSError, ValueError, KeyError, TypeError, RuntimeError) as exc:
            print(f"Skipping media receipt {receipt} ({exc})", file=sys.stderr)
    removed = trim(pending[True], budget, keep_latest=False)
    removed += trim(pending[False], failed_budget, keep_latest=True)
    if removed:
        print(f"Retired {removed / 2**20:.1f} MiB of raw harness media. Reports retained.", file=sys.stderr)


def trim(runs, budget, keep_latest):
    removed = 0
    total = sum(stamp[-1] for _, _, files in runs for _, stamp in files)
    runs.sort()
    if keep_latest and runs:
        runs.pop()
    for _, receipt, matches in runs:
        if total <= budget:
            break
        for path, saved in matches:
            if identity(path) == saved:
                path.unlink()
                removed += saved[-1]
                total -= saved[-1]
        receipt.unlink()
    return removed


@contextmanager
def media_session(args):
    INDEX.mkdir(parents=True, exist_ok=True)
    with (INDEX / "lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_SH)
        yield
        fcntl.flock(lock, fcntl.LOCK_UN)
        if args.keep_media:
            return
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return
        try:
            inputs = {p.resolve() for p in (getattr(args, "reference", None), getattr(args, "video", None)) if p}
            prune_media(args.media_budget_mib * 2**20, args.failed_media_budget_mib * 2**20, inputs)
        except (OSError, RuntimeError) as exc:
            print(f"Media cleanup skipped ({exc})", file=sys.stderr)
