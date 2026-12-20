#!/usr/bin/env python3
import argparse
import csv
import random
from dataclasses import astuple, replace
from pathlib import Path

from radio import FaultSample, Sample

FAULTS = ("uplink", "feedback", "mtu", "hold", "duplicates", "bufferbloat",
          "flapping", "shared", "tunnel", "burst", "captive")


def generate(path, seconds, seed, links):
    if not 24 <= seconds <= 28800 or links not in (2, 3):
        raise ValueError("Use 24–28800 seconds and two or three links")
    rng = random.Random(seed)
    healthy = [FaultSample(0, name, rate, 30, rtt, 3, 0.05, 0, 1, 80)
               for name, rate, rtt in [("wifi", 12, 22), ("5g-a", 8, 42), ("5g-b", 6, 65)][:links]]
    rows = list(healthy)
    cycles = max(1, (seconds - 8) // 33)
    width = (seconds - 8) / (cycles * len(FAULTS))
    for index in range(cycles * len(FAULTS)):
        if index % len(FAULTS) == 0:
            faults = list(FAULTS)
            rng.shuffle(faults)
        fault = faults.pop()
        start = round(3 + width * (index + rng.uniform(0, 0.15)), 3)
        end = round(start + width * rng.uniform(0.5, 0.8), 3)
        affected = [rng.choice(healthy)]
        if fault == "tunnel":
            affected = healthy
            end = min(end, start + rng.uniform(0.7, 2.8))
        elif fault == "shared":
            affected = healthy[1:] if links == 3 else healthy
        elif fault == "captive":
            affected = healthy[:1]
        for base in affected:
            sample = replace(base, second=start, fault=fault)
            if fault == "uplink":
                sample = replace(sample, up_mbps=0)
            elif fault == "feedback":
                sample = replace(sample, down_mbps=0)
            elif fault == "mtu":
                sample = replace(sample, mtu=rng.randint(980, 1320))
            elif fault == "hold":
                sample = replace(sample, release=round(min(start + rng.uniform(0.3, 1.4), end), 3))
            elif fault == "duplicates":
                sample = replace(sample, duplicate_pct=rng.randint(5, 25), jitter_ms=45)
            elif fault == "bufferbloat":
                sample = replace(sample, up_mbps=round(rng.uniform(0.2, 1.4), 3), queue_kb=512, rtt_ms=145)
            elif fault == "shared":
                sample = replace(sample, up_mbps=0.35, down_mbps=0.15, loss_pct=4, rtt_ms=210, burst=6)
            elif fault == "burst":
                sample = replace(sample, loss_pct=25, return_loss_pct=15, burst=rng.randint(3, 12), jitter_ms=90)
            else:
                sample = replace(sample, up_mbps=0, down_mbps=0)
            rows.append(sample)
            if fault == "flapping":
                for step in range(1, 5):
                    rows.append(replace(base if step % 2 else sample,
                                        second=round(start + step * (end - start) / 5, 3), fault=fault))
            rows.append(replace(base, second=round(end, 3)))
    with path.open("w", newline="") as file:
        writer = csv.writer(file)
        writer.writerow([*Sample.__annotations__, *FaultSample.__annotations__])
        writer.writerows(astuple(row) for row in sorted(rows, key=lambda row: row.second))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Generate a seeded field-failure trace for harness.py --trace")
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--seconds", type=int, default=60)
    parser.add_argument("--seed", type=int, default=19)
    parser.add_argument("--links", type=int, choices=[2, 3], default=3)
    args = parser.parse_args()
    generate(args.out, args.seconds, args.seed, args.links)
