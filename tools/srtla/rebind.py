import csv
import ipaddress
import json
import re
import selectors
import socket
import time
from dataclasses import dataclass

HOST = "127.0.0.1"
TYPES = {0x0000: "srt-handshake", 0x0001: "srt-keepalive", 0x0002: "srt-ack", 0x0003: "srt-nak",
         0x0004: "srt-congestion", 0x0005: "srt-shutdown", 0x0006: "srt-ackack", 0x0007: "srt-dropreq",
         0x0008: "srt-peererror", 0x1000: "srtla-keepalive", 0x1100: "srtla-ack", 0x1200: "srtla-reg1",
         0x1201: "srtla-reg2", 0x1202: "srtla-reg3", 0x1210: "srtla-reg-err", 0x1211: "srtla-reg-ngp",
         0x1212: "srtla-reg-nak"}
RECOGNIZED = set(TYPES.values()) - {"srtla-reg1", "srtla-reg2", "srtla-reg-err", "srtla-reg-ngp", "srtla-reg-nak", "short"}
FIELDS = ("link", "generation", "address", "port", "opened_s", "retired_s", "sent", "first_sent_s",
          "receiver_packets", "first_receiver_s", "first_receiver_type", "recognized_s", "recognized_type",
          "recognized_after_ms", "last_receiver_s", "stale_packets", "last_stale_s", "rejections", "send_errors", "receiver_log")


@dataclass(frozen=True)
class Event:
    second: float
    link: str
    address: str | None = None


def parse(specs, names):
    events = []
    for spec in specs or []:
        for item in spec.split(","):
            match = re.fullmatch(r"(\d+(?:\.\d+)?):([^@:]+)(?:@(.+))?", item.strip())
            if not match:
                raise ValueError(f"Invalid rebind event {item!r}, expected SECONDS:LINK[@ADDRESS]")
            link = match[2]
            if link.isdigit() and link not in names:
                if int(link) >= len(names):
                    raise ValueError(f"Rebind link index {link} is out of range for {', '.join(names)}")
                link = names[int(link)]
            if link not in names:
                raise ValueError(f"Unknown rebind link {link!r}, expected one of {', '.join(names)}")
            address = match[3]
            if address is not None:
                try:
                    ip = ipaddress.ip_address(address)
                except ValueError:
                    ip = None
                if (not isinstance(ip, ipaddress.IPv4Address) or ip.is_multicast or ip.is_unspecified
                        or ip.is_reserved or ip.is_link_local):
                    raise ValueError(f"Rebind address {address!r} must be a unicast IPv4 address on this host")
            events.append(Event(float(match[1]), link, address))
    return sorted(events, key=lambda event: event.second)


def unavailable(events):
    problems = []
    for address in sorted({event.address for event in events if event.address}):
        with socket.socket(type=socket.SOCK_DGRAM) as probe:
            try:
                probe.bind((address, 0))
                with socket.socket(type=socket.SOCK_DGRAM) as receiver:
                    receiver.bind((HOST, 0))
                    probe.connect(receiver.getsockname())
                    receiver.sendto(b"probe", probe.getsockname())
                    probe.settimeout(0.5)
                    probe.recv(5)
            except OSError as error:
                problems.append(f"{address}: {error.strerror or error}")
    return problems


def classify(packet):
    if len(packet) < 2:
        return "short"
    value = int.from_bytes(packet[:2], "big")
    if not value & 0x8000:
        return "srt-data"
    return TYPES.get(value & 0x7FFF, f"control-{value & 0x7FFF:04x}")


def registrations(text):
    found = {}
    for line in text.splitlines():
        match = re.match(r"(\S+:\d+) \(group [^)]*\): (connection registration|connection removed \(timed out\))", line)
        if match:
            found.setdefault(match[1], []).append(match[2])
    return found


class Rebinder:
    def __init__(self, events, names, selector, server, clock=time.monotonic, resume=0):
        self.server = server
        self.events = list(events)
        self.names = list(names)
        self.selector = selector
        self.clock = clock
        self.start = None
        self.fired = []
        self.paths = []
        self.current = []
        self.owners = {}
        addresses = dict.fromkeys(names, HOST)
        while self.events and self.events[0].second < resume:
            prior = self.events.pop(0)
            if prior.address:
                addresses[prior.link] = prior.address
        try:
            for i, name in enumerate(self.names):
                self.current.append(self.open(i, addresses[name], None))
        except OSError:
            self.close()
            raise

    def open(self, i, address, event):
        sock = socket.socket(type=socket.SOCK_DGRAM)
        try:
            sock.bind((address, 0))
            sock.connect(self.server)
        except OSError:
            sock.close()
            raise
        sock.setblocking(False)
        generation = sum(path["link"] == self.names[i] for path in self.paths)
        path = dict.fromkeys(FIELDS)
        path.update(link=self.names[i], generation=generation, address=sock.getsockname()[0],
                    port=sock.getsockname()[1], opened_s=event, sent=0, receiver_packets=0, stale_packets=0,
                    rejections=0, send_errors=0)
        self.paths.append(path)
        self.owners[sock] = (i, path)
        self.selector.register(sock, selectors.EVENT_READ, i)
        return sock

    def change_server(self, server):
        self.server = server
        for sock in self.current:
            sock.connect(server)

    def elapsed(self):
        return None if self.start is None else round(self.clock() - self.start, 3)

    def tick(self, start):
        self.start = start
        if start is None:
            return
        t = self.clock() - start
        while self.events and self.events[0].second <= t:
            event = self.events.pop(0)
            i = self.names.index(event.link)
            old = self.current[i]
            self.current[i] = self.open(i, event.address or self.owners[old][1]["address"], round(t, 3))
            self.owners[old][1]["retired_s"] = round(t, 3)
            self.fired.append(dict(second=event.second, fired_s=round(t, 3), link=event.link,
                                   old_port=self.owners[old][1]["port"], new_port=self.paths[-1]["port"],
                                   old_address=self.owners[old][1]["address"], new_address=self.paths[-1]["address"]))

    def owns(self, sock):
        return sock in self.owners

    def send(self, i, packet):
        sock = self.current[i]
        path = self.owners[sock][1]
        path["sent"] += 1
        if path["first_sent_s"] is None:
            path["first_sent_s"] = self.elapsed()
        try:
            sock.send(packet)
        except OSError:
            path["send_errors"] += 1

    def read(self, sock):
        i, path = self.owners[sock]
        try:
            packet = sock.recv(2048)
        except OSError:
            return None
        t = self.elapsed()
        kind = classify(packet)
        if sock is not self.current[i]:
            path["stale_packets"] += 1
            path["last_stale_s"] = t
            return None
        path["receiver_packets"] += 1
        path["last_receiver_s"] = t
        if path["first_receiver_s"] is None:
            path["first_receiver_s"] = t
            path["first_receiver_type"] = kind
        if kind in ("srtla-reg-ngp", "srtla-reg-err", "srtla-reg-nak"):
            path["rejections"] += 1
        if path["recognized_s"] is None and kind in RECOGNIZED:
            path["recognized_s"] = t
            path["recognized_type"] = kind
            if path["opened_s"] is not None and t is not None:
                path["recognized_after_ms"] = round((t - path["opened_s"]) * 1000, 1)
        return i, packet

    def summary(self):
        rebound = [path for path in self.paths if path["opened_s"] is not None]
        delays = [path["recognized_after_ms"] for path in rebound if path["recognized_after_ms"] is not None]
        return dict(scheduled=len(self.fired) + len(self.events), fired=len(self.fired),
                    recognized=sum(path["recognized_s"] is not None for path in rebound),
                    max_recognized_after_ms=max(delays, default=None),
                    stale_packets=sum(path["stale_packets"] for path in self.paths),
                    rejections=sum(path["rejections"] for path in self.paths))

    def export(self, folder, receiver_log=None):
        found = registrations(receiver_log.read_text(errors="replace")) if receiver_log and receiver_log.is_file() else {}
        for path in self.paths:
            path["receiver_log"] = ";".join(found.get(f"{path['address']}:{path['port']}", [])) or None
        with (folder / "rebind.csv").open("w", newline="") as file:
            writer = csv.DictWriter(file, FIELDS)
            writer.writeheader()
            writer.writerows(self.paths)
        (folder / "rebind.json").write_text(json.dumps(
            dict(summary=self.summary(), events=self.fired, pending=[vars(event) for event in self.events],
                 paths=self.paths, receiver_log=str(receiver_log) if found else None), indent=2) + "\n")

    def close(self):
        for sock in self.owners:
            try:
                self.selector.unregister(sock)
            except (KeyError, ValueError, RuntimeError):
                pass
            sock.close()
        self.owners = {}
