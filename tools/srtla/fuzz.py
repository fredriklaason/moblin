#!/usr/bin/env python3
import argparse
import csv
import random
from dataclasses import astuple, replace
from pathlib import Path

from radio import FaultSample, Sample

FAULTS = ("uplink", "feedback", "mtu", "hold", "duplicates", "bufferbloat",
          "flapping", "shared", "tunnel", "burst", "captive")
OVERLAP_FAULTS = ("wifi-loss", "overload", "ack-blackout", "overload-ack", "recovery")
INCIDENTS = {
    2: [("triple", (("wifi", "wifi-loss"), ("5g-a", "overload-ack"))),
        ("wifi-overload", (("wifi", "wifi-loss"), ("5g-a", "overload"))),
        ("wifi-ack", (("wifi", "wifi-loss"), ("5g-a", "ack-blackout"))),
        ("overload-ack", (("5g-a", "overload"), ("wifi", "ack-blackout"))),
        ("double-ack", (("wifi", "ack-blackout"), ("5g-a", "ack-blackout")))],
    3: [("triple", (("wifi", "wifi-loss"), ("5g-a", "overload"), ("5g-b", "ack-blackout"))),
        ("triple", (("wifi", "wifi-loss"), ("5g-b", "overload"), ("5g-a", "ack-blackout"))),
        ("wifi-overload", (("wifi", "wifi-loss"), ("5g-a", "overload"))),
        ("wifi-ack", (("wifi", "wifi-loss"), ("5g-b", "ack-blackout"))),
        ("tower", (("5g-a", "overload"), ("5g-b", "overload"))),
        ("overload-ack", (("5g-b", "overload"), ("wifi", "ack-blackout"))),
        ("double-ack", (("5g-a", "ack-blackout"), ("wifi", "ack-blackout")))],
}


def healthy_links(links):
    return [FaultSample(0, name, rate, 30, rtt, 3, 0.05, 0, 1, 80)
            for name, rate, rtt in [("wifi", 12, 22), ("5g-a", 8, 42), ("5g-b", 6, 65)][:links]]


def overloaded(base, severity, second, fault):
    return replace(base, second=second, fault=fault,
                   up_mbps=round(base.up_mbps * (0.3 - 0.27 * severity), 3),
                   down_mbps=0 if fault == "overload-ack" else round(30 * (0.6 - 0.5 * severity), 3),
                   rtt_ms=round(base.rtt_ms + 80 + 400 * severity), jitter_ms=round(20 + 100 * severity),
                   loss_pct=round(0.5 + 7.5 * severity, 2), burst=round(2 + 8 * severity, 1),
                   queue_kb=round(256 + 768 * severity))


def incident_rows(rng, base, fault, lead, start, end, healed, severity):
    rows = []
    if fault == "wifi-loss":
        rows.append(replace(base, second=lead, fault=fault,
                            up_mbps=round(base.up_mbps * (0.5 - 0.4 * severity), 3),
                            rtt_ms=round(base.rtt_ms + 60 + 200 * severity),
                            jitter_ms=round(20 + 60 * severity), loss_pct=round(10 + 40 * severity, 1),
                            return_loss_pct=round(5 + 30 * severity, 1)))
        rows.append(replace(base, second=start, fault=fault, up_mbps=0, down_mbps=0))
        rows.append(replace(base, second=end, fault="recovery",
                            up_mbps=round(base.up_mbps * rng.uniform(0.3, 0.7), 3),
                            rtt_ms=base.rtt_ms * 2, jitter_ms=15, loss_pct=1))
    elif fault in ("overload", "overload-ack"):
        rows.append(overloaded(base, severity / 2, lead, fault))
        rows.append(overloaded(base, severity, start, fault))
        rows.append(replace(overloaded(base, severity / 3, end, "recovery"),
                            down_mbps=round(30 * (0.6 - 0.25 * severity), 3)))
    else:
        rows.append(replace(base, second=start, fault=fault, down_mbps=0))
        rows.append(replace(base, second=end, fault="recovery", return_loss_pct=5,
                            rtt_ms=round(base.rtt_ms + 40 + 160 * severity)))
    rows.append(replace(base, second=healed))
    return rows


def overlap_rows(rng, seconds, links):
    healthy = {base.link: base for base in healthy_links(links)}
    rows = list(healthy.values())
    catalog = INCIDENTS[links]
    cycles = max(1, (seconds - 8) // (5 * len(catalog)))
    plan = []
    for _ in range(cycles):
        incidents = list(catalog)
        rng.shuffle(incidents)
        timings = ["simultaneous", "staggered", "rolling"] * len(catalog)
        rng.shuffle(timings)
        for kind, parts in incidents:
            timing = timings.pop()
            if len(parts) == 3 and timing == "rolling":
                timing = rng.choice(["simultaneous", "staggered"])
            plan.append((kind, parts, timing, rng.uniform(0.6, 1.6)))
    scale = (seconds - 8) / sum(weight for *_, weight in plan)
    t0 = 3
    for kind, parts, timing, weight in plan:
        width = weight * scale
        window = width * 0.85
        begin = t0 + width * rng.uniform(0, 0.1)
        order = list(parts)
        rng.shuffle(order)
        gap = window * rng.uniform(0.1, 0.15)
        handover = begin + window * rng.uniform(0.45, 0.55)
        for index, (link, fault) in enumerate(order):
            if timing == "simultaneous":
                start = begin + window * (0.12 + rng.uniform(0, 0.02))
                end = begin + window * rng.uniform(0.55, 0.82)
            elif timing == "staggered":
                start = begin + window * 0.12 + index * gap
                end = begin + window * rng.uniform(0.55, 0.82)
            elif index == 0:
                start = begin + window * 0.12
                end = handover
            else:
                start = handover - window * rng.uniform(0.02, 0.08)
                end = begin + window * rng.uniform(0.75, 0.82)
            lead = start - window * rng.uniform(0.04, 0.12)
            healed = end + window * rng.uniform(0.08, 0.18)
            times = [round(x, 3) for x in (lead, start, end, healed)]
            rows.extend(incident_rows(rng, healthy[link], fault, *times, round(rng.random(), 3)))
        t0 += width
    return rows


def single_rows(rng, seconds, links):
    healthy = healthy_links(links)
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
    return rows


def generate(path, seconds, seed, links, overlap=False):
    if not 24 <= seconds <= 28800 or links not in (2, 3):
        raise ValueError("Use 24–28800 seconds and two or three links")
    rng = random.Random(seed)
    rows = (overlap_rows if overlap else single_rows)(rng, seconds, links)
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
    parser.add_argument("--overlap", action="store_true",
                        help="Overlapping Wi-Fi loss, cellular overload and ACK blackout on different links")
    args = parser.parse_args()
    generate(args.out, args.seconds, args.seed, args.links, args.overlap)
