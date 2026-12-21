import csv
from pathlib import Path

from radio import Sample


RTT_PROFILES = ("steady", "distant", "asymmetric", "collapse", "queue", "handoff")
GROUP_PROFILES = ("repeat", "interrupted", "split")
SETUP_LOSSES = {"triplet": ["induction-reply"] * 3, "lost-final": ["conclusion-reply"] * 3,
                "slow-final": ["conclusion-reply"], "slow-start": ["induction"]}


def safeguard_cases(suite, combined=False, seed=None, adaptive_walk=False):
    if adaptive_walk:
        events = ("walk",)
        arms = ("control", "paced", "conditional", "fight", "fight-paced", "fight-conditional")
    elif combined:
        events = ("distant-restart", "collapse-restart", "handoff-restart")
        arms = ("fight", "calibrated-paced", "guarded-fight", "guarded-fight-conditional")
    elif suite == "rtt":
        events = RTT_PROFILES
        arms = ("fight", "calibrated", "guarded-fight")
    elif suite == "pacing":
        events = ("shallow", "deep", "walk")
        arms = ("control", "paced", "conditional")
    else:
        raise ValueError("Safeguards require a pacing or RTT suite")
    for event in events:
        for latency in (1000, 2000, 3000):
            for arm in arms:
                yield event, "belabox-patched", seed if seed is not None else 2100 + latency // 1000, latency, 10000, arm


def rate_cases():
    for event in ("shallow", "walk"):
        for latency in (1000, 2000, 3000):
            for arm in ("paced", "slower", "extended"):
                yield event, "belabox-patched", 2050 + latency // 1000, latency, 10000, arm


def combined_cases():
    for event in ("distant", "collapse", "handoff"):
        for seed in (2041, 2042):
            for arm in ("fight", "calibrated", "fight-paced", "calibrated-paced"):
                yield event + "-restart", "belabox-patched", seed, 2000, 10000, arm


def field_cases(suite):
    if suite == "pacing":
        for event in ("shallow", "deep", "walk"):
            for latency in (1000, 2000, 3000):
                for arm in ("control", "paced", "drain", "longer"):
                    yield event, "belabox-patched", 2030 + latency // 1000, latency, 10000, arm
    if suite == "group":
        for event in GROUP_PROFILES:
            for latency in (1000, 2000, 3000):
                for arm in ("control", "both"):
                    yield event, "belabox-patched", 2010 + latency // 1000, latency, 4500, arm
    if suite == "handshake":
        for receiver in ("belabox-patched", "patched"):
            for event in SETUP_LOSSES:
                for arm in ("control", "retry"):
                    yield event, receiver, 2021, 2000, 4500, arm
    if suite == "rtt":
        for event in RTT_PROFILES:
            for seed, latency, rate in ((2001, 1000, 6000), (2002, 2000, 8000), (2003, 3000, 10000)):
                for arm in ("fight", "calibrated"):
                    yield event, "belabox-patched", seed, latency, rate, arm


def profile(name):
    links = ("wifi", "5g-a", "5g-b")
    rates = (10, 8, 6)
    local = (24, 50, 70)
    distant = (180, 215, 260)
    changes = {
        "repeat": [(0, rates, local)],
        "split": [(0, rates, local), (4, (10, 0, 6), local), (7, rates, local)],
        "interrupted": [(0, rates, local), (3.3, (0, 0, 0), local), (5, (0, 0, 3), local), (6.4, rates, local)],
        "steady": [(0, rates, local)],
        "distant": [(0, rates, distant)],
        "asymmetric": [(0, rates, (36, 185, 345)), (3, (0, 6, 8), (36, 185, 345)),
                       (8, (10, 2, 3), (36, 185, 345))],
        "collapse": [(0, rates, distant), (3.5, (0, 0.6, 0.3), (200, 320, 400)),
                     (6, (0, 1, 1), distant), (8, rates, distant)],
        "queue": [(0, rates, local), (2, (0.25, 0.45, 0.3), local),
                  (5, (1.2, 1.5, 1.3), local), (8, rates, local)],
        "handoff": [(0, rates, distant), (3, (0, 4, 1), distant), (5, (0, 0, 0), distant),
                    (6.2, (0, 1, 0), distant), (8, (0, 8, 2), local), (10, rates, local)],
    }
    for second, uploads, delays in changes[name]:
        for index, (link, rate, rtt) in enumerate(zip(links, uploads, delays)):
            slow_return = name == "asymmetric" and index == 1
            yield Sample(second, link, rate, 0.2 if slow_return else 25, rtt, rtt * 0.06,
                         0, 4 if slow_return else 0, 2, 160 if name == "queue" else 80)


def write_profiles(root, cases):
    for name in sorted({case[0].removesuffix("-restart") for case in cases} & set(RTT_PROFILES + GROUP_PROFILES)):
        with (Path(root) / f"{name}.csv").open("w", newline="") as stream:
            writer = csv.DictWriter(stream, fieldnames=Sample.__annotations__)
            writer.writeheader()
            writer.writerows(vars(row) for row in profile(name))
