#!/usr/bin/env python3
import argparse
import csv
import hashlib
import struct
import subprocess
import tempfile
import zipfile
import zlib
from pathlib import Path
from statistics import median

from radio import Sample, read_trace

ROOT = Path(__file__).resolve().parent / ".build" / "field"
ARCHIVE = "https://zenodo.org/records/16919305/files/dataset.zip?download=1"
MEDIA = "https://upload.wikimedia.org/wikipedia/commons/"
MARKET = "Take_a_stroll_through_Greenwich_Market%2C_one_of_London%E2%80%99s_most_vibrant_street_markets%21.webm"
FILES = {
    "greenwich.prefix": (MEDIA + f"transcoded/e/eb/{MARKET}/{MARKET}.1080p.vp9.webm",
                         "e021b4ce102b3447d7dc7f8781644d4968467449f989d9689efc1daf1854a2c6"),
    "dataset.zip": (ARCHIVE, "b6999fe66f7231dc0449c138b26c89eb3c4ee3948a745aaa7746690360307928"),
    "shibuya.webm": (MEDIA + "5/53/Shibuya_Crossing%2C_Tokyo%2C_Japan_%28video%29.webm",
                     "b002bee56f416eddcc4dc3fb78079fe1ef4b13d47bf925930ee20a22a7487cde"),
    "kabukicho.prefix": (MEDIA + "e/ed/Neo_Tokyo_-_Kabukicho_-TOKYO_-_JAPAN_tour.webm",
                         "1961696815cb784ef27e2e2a2b68a54e53d897b00e54591e8963321540445424"),
}
WINDOWS = {"cell-fade": 3085, "sat-fade": 3406, "dual-dip": 4430}
SECONDS = 36


def credits(video, trace):
    sources = []
    commons = "https://commons.wikimedia.org/wiki/File:"
    licenses = "https://creativecommons.org/licenses/"
    videos = {
        "greenwich": ("Step Out London", MARKET, "by/3.0"),
        "kabukicho": ("Geisha Tv", FILES["kabukicho.prefix"][0].split("/")[-1], "by/3.0"),
        "shibuya": ("Basile Morin", FILES["shibuya.webm"][0].split("/")[-1], "by-sa/4.0"),
    }
    if video and video.stem in videos and video.resolve() == ROOT / f"{video.stem}.webm":
        author, title, license_id = videos[video.stem]
        sources.append((f"Video excerpt by {author}, scaled and re-encoded", commons + title, licenses + license_id + "/"))
    if trace and trace.resolve().parent == ROOT and trace.stem in {*WINDOWS, "rtt-spike"}:
        sources.append((f"Adapted {trace.stem} measurements by Aalborg University",
                        "https://doi.org/10.5281/zenodo.16919305", licenses + "by-sa/4.0/"))
    return sources


def digest(path):
    with path.open("rb") as file:
        sha = hashlib.sha256()
        for block in iter(lambda: file.read(1024 * 1024), b""):
            sha.update(block)
        return sha.hexdigest()


def fetch(name):
    url, expected = FILES[name]
    path = ROOT / name
    if path.exists() and digest(path) == expected:
        return path
    with tempfile.TemporaryDirectory(dir=ROOT) as folder:
        tmp = Path(folder) / name
        limit = ["--range", "0-67108863", "--max-filesize", "67108864"] if name.endswith(".prefix") else []
        subprocess.run(["curl", "-fsSL", "--retry", "2", *limit, "-o", tmp, url], check=True)
        if digest(tmp) != expected:
            raise ValueError(f"Unexpected SHA-256 for {url}")
        tmp.replace(path)
    return path


def tables(archive, name, columns):
    raw = archive.read(f"{name}_data.mat")
    pos = 128
    while pos < len(raw):
        kind, size = struct.unpack_from("<II", raw, pos)
        if kind != 15:
            raise ValueError("Expected a compressed MATLAB matrix")
        pos += 8
        matrix = zlib.decompress(raw[pos:pos + size])
        pos += size

    def vector(offset, count):
        header = struct.unpack_from("<14I", matrix, offset)
        if header != (14, 8 * count + 48, 6, 8, 6, 0, 5, 8, count, 1, 1, 0, 9, 8 * count):
            raise ValueError("Unexpected COMMECT column layout")
        return struct.unpack_from(f"<{count}d", matrix, offset + 56)

    return {link: list(zip(vector(time, count), vector(value, count)))
            for link, (time, value, count) in columns.items()}


def window(pairs, start, duration, uplink):
    for link, samples in pairs.items():
        before = None
        rows = []
        for stamp, value in samples:
            if uplink and stamp % 1000:
                continue
            if stamp <= start:
                before = (stamp, value)
            elif stamp < start + duration * 1000:
                rows.append((stamp, value))
        if before is None or start - before[0] > 3000:
            raise ValueError(f"No initial observation for {link}")
        for stamp, value in [before, *rows]:
            yield max(0, stamp - start) / 1000, link, value, stamp


def route(name, pairs, start, latency):
    uplink = latency is not None
    samples = sorted(window(pairs, start, SECONDS, uplink))
    path = ROOT / f"{name}.csv"
    with path.open("w", newline="") as file, (ROOT / f"{name}.observations.csv").open("w", newline="") as evidence:
        writer = csv.writer(file)
        writer.writerow(Sample.__annotations__)
        audit = csv.writer(evidence)
        audit.writerow(["second", "link", "observed_unix_ms", "uplink_bps" if uplink else "rtt_ms"])
        for t, link, value, stamp in samples:
            rate, delay = (value / 1e6, latency[link]) if uplink else (10, value)
            writer.writerow([t, link, rate, 20, delay, 0, 0, 0, 1, 80])
            audit.writerow([t, link, stamp, value])
    read_trace(path, SECONDS)
    print(path)


def main():
    parser = argparse.ArgumentParser(description="Prepare 36-second COMMECT routes and licensed Tokyo footage")
    parser.add_argument("--video", choices=["shibuya", "kabukicho", "greenwich", "all", "none"], default="shibuya")
    args = parser.parse_args()
    ROOT.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(fetch("dataset.zip")) as archive:
        rates = tables(archive, "uplink", {"5g": (1288, 109760, 4501), "starlink": (404152, 510680, 4420)})
        pings = tables(archive, "latency", {"5g": (1288, 1113200, 46311), "starlink": (5264968, 6369320, 45996)})
    latency = {link: median(value for _, value in samples) for link, samples in pings.items()}
    for name, offset in WINDOWS.items():
        route(name, rates, rates["5g"][0][0] + offset * 1000, latency)
    route("rtt-spike", pings, 1720433050000, None)
    if args.video in ("all", "shibuya"):
        print(fetch("shibuya.webm"))
    for video in ("greenwich", "kabukicho"):
        if args.video not in ("all", video):
            continue
        path = ROOT / f"{video}.webm"
        subprocess.run(["ffmpeg", "-v", "error", "-y", "-i", fetch(f"{video}.prefix"), "-t", "48",
                        "-map", "0:v:0", "-c", "copy", path], check=True)
        print(path)


if __name__ == "__main__":
    main()
