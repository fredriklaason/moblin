#!/usr/bin/env python3
import argparse
import csv
import ipaddress
import math
import statistics
import struct
import subprocess
import threading
from collections import defaultdict
from pathlib import Path

from radio import Sample


class Recorder:
    def __init__(self, names):
        self.names = names
        self.start = None
        self.sent = defaultdict(list)
        self.pending = {}
        self.echo = {}
        self.samples = defaultdict(list)
        self.replies = defaultdict(int)
        self.keepalives = defaultdict(int)
        self.last_ack = {}
        self.last = 0

    def observe(self, now, name, outgoing, data, size):
        if len(data) < 4:
            return
        if self.start is None:
            if not outgoing or data[0] >= 128:
                return
            self.start = now
        t = max(0, now - self.start)
        self.last = max(self.last, t)
        key = (name, int(t))
        if not outgoing:
            self.replies[key] += 1
        if data[:2] == b"\x90\x00" and len(data) >= 10:
            token = name, data[2:10]
            if outgoing:
                self.echo[token] = t
                self.keepalives[key] += 1
            elif token in self.echo:
                start = self.echo.pop(token)
                self.samples[name, int(start)].append((t - start) * 1000)
        elif outgoing and data[0] < 128:
            sn = int.from_bytes(data[:4], "big")
            row = [t, size, False]
            self.sent[key].append(row)
            self.pending[name, sn] = row
        elif not outgoing and data[:2] == b"\x91\x00":
            for sn, in struct.iter_unpack(">I", data[4:len(data) // 4 * 4]):
                row = self.pending.pop((name, sn), None)
                if row is not None:
                    row[2] = True
                    self.last_ack[name] = max(row[0], self.last_ack.get(name, 0))

    def export(self, folder, budgets, seconds=None):
        seconds = seconds or int(self.last)
        if seconds < 3 or any(name not in self.last_ack for name in self.names):
            raise ValueError("Need at least three seconds and SRTLA data ACKs on every path")
        folder.mkdir(parents=True, exist_ok=True)
        with (folder / "observations.csv").open("w", newline="") as raw, (folder / "replay.csv").open("w", newline="") as trace:
            observations = csv.writer(raw)
            observations.writerow(["second", "link", "sent", "acked", "eligible", "offered_mbps",
                                   "replies", "echo_rtt_ms", "probes"])
            output = csv.writer(trace)
            output.writerow(Sample.__annotations__)
            for name in self.names:
                up, down, queue = budgets[name]
                samples = [v for (link, _), values in self.samples.items() if link == name for v in values]
                if not samples:
                    raise ValueError(f"No echoed SRTLA keepalives for {name}")
                rtt = statistics.median(samples)
                recent = []
                for second in range(seconds):
                    key = (name, second)
                    sent = self.sent[key]
                    eligible = [row for row in sent if row[0] <= self.last_ack[name]]
                    lost = [not row[2] for row in eligible]
                    runs = sum(v and (i == 0 or not lost[i - 1]) for i, v in enumerate(lost))
                    echo = self.samples[key]
                    if echo:
                        rtt = statistics.median(echo)
                        recent = (recent + echo)[-5:]
                    offered = sum(row[1] for row in sent) * 8 / 1e6
                    observations.writerow([second, name, len(sent), len(lost) - sum(lost), len(lost),
                                           round(offered, 5), self.replies[key],
                                           round(rtt, 2) if echo else "", self.keepalives[key]])
                    silent = (self.keepalives[key] > 0 and not echo and not self.replies[key]
                              and not any(row[2] for row in sent))
                    jitter = statistics.pstdev(recent) / 2 if recent else 0
                    output.writerow([second, name, 0 if silent else up, 0 if silent else down,
                                     round(rtt, 2), round(jitter, 2), round(100 * sum(lost) / max(len(lost), 1), 3),
                                     0, round(sum(lost) / runs, 2) if runs else 1, queue])


def datagrams(lines):
    stamp = None
    data = bytearray()
    for line in lines:
        if line.strip().startswith("0x") and ":" in line:
            data.extend(bytes.fromhex(line.split(":", 1)[1]))
        elif line and line[0].isdigit():
            if stamp is not None:
                yield stamp, data
            stamp = float(line.split()[0])
            data = bytearray()
    if stamp is not None:
        yield stamp, data


def capture(args):
    if not 3 <= args.seconds <= 28800 or not 1 <= args.port <= 65535:
        raise ValueError("Invalid capture duration or UDP port")
    addresses = {}
    budgets = {}
    for value in args.link:
        label, address, up, down, queue = value.split(",")
        addresses[ipaddress.ip_address(address).packed] = label
        budgets[label] = tuple(map(float, (up, down, queue)))
    if len(addresses) != len(budgets) or len(budgets) != len(args.link) or len(budgets) not in (2, 3):
        raise ValueError("Use two or three distinct labels and sender addresses")
    if any(not all(math.isfinite(x) and x > 0 for x in b) or b[2] < 1.36 for b in budgets.values()):
        raise ValueError("Invalid link budgets")
    server = ipaddress.ip_address(args.host)
    recorder = Recorder(list(budgets))
    mode = ["-r", args.pcap] if args.pcap else ["-i", args.interface, "-s", "128", "-p"]
    with subprocess.Popen(["tcpdump", "-l", "-nn", "-tt", "-x", *mode,
                           f"udp and host {server} and port {args.port}"], stdout=subprocess.PIPE,
                          text=True) as proc:
        limit = threading.Timer(args.seconds + 10, proc.terminate)
        if args.interface:
            limit.start()
        try:
            for stamp, raw in datagrams(proc.stdout):
                if not raw:
                    continue
                if raw[0] >> 4 == 4 and len(raw) >= 28 and raw[9] == 17:
                    src, dst, offset = bytes(raw[12:16]), bytes(raw[16:20]), (raw[0] & 15) * 4
                elif raw[0] >> 4 == 6 and len(raw) >= 48 and raw[6] == 17:
                    src, dst, offset = bytes(raw[8:24]), bytes(raw[24:40]), 40
                else:
                    continue
                outgoing = dst == server.packed
                label = addresses.get(src if outgoing else dst)
                if label and len(raw) >= offset + 8:
                    length = int.from_bytes(raw[offset + 4:offset + 6], "big")
                    recorder.observe(stamp, label, outgoing, bytes(raw[offset + 8:]), length + offset)
                if recorder.last >= args.seconds:
                    break
        except KeyboardInterrupt:
            pass
        finally:
            limit.cancel()
            if proc.poll() is None:
                proc.terminate()
    recorder.export(args.out, budgets)
    print(f"{int(recorder.last)} seconds recorded in {args.out}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--interface")
    source.add_argument("--pcap", type=Path)
    parser.add_argument("--host", required=True)
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--link", action="append", required=True, metavar="NAME,SENDER_IP,UP_MBPS,DOWN_MBPS,QUEUE_KB")
    parser.add_argument("--seconds", type=int, default=300)
    parser.add_argument("--out", type=Path, required=True)
    try:
        capture(parser.parse_args())
    except ValueError as exc:
        parser.error(str(exc))
