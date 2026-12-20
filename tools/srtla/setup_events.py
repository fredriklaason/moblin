import csv
import heapq
import os
import selectors
import socket
import time
from contextlib import ExitStack

from rebind import classify

FLIGHTS = ("induction", "induction-reply", "conclusion", "conclusion-reply",
           "create", "created", "join", "joined", "probe", "no-group")


class SetupEvents:
    def __init__(self, file, drops):
        self.writer = csv.writer(file)
        self.writer.writerow(["second", "link", "direction", "message", "bytes", "drop"])
        self.drops = drops
        self.group = None
        self.registered = set()

    def observe(self, t, link, upstream, packet, reason):
        if packet[:2] == b"\x80\x00" and len(packet) >= 64:
            kind = {1: "induction", 0xffffffff: "conclusion"}.get(int.from_bytes(packet[36:40], "big"))
            if not kind:
                return reason
            if not upstream:
                kind += "-reply"
        elif packet[:2] == b"\x92\x01" and len(packet) == 258:
            if upstream:
                kind = "join" if self.group == packet else "probe"
            else:
                kind = "created"
        else:
            kind = {"srtla-reg1": "create", "srtla-reg3": "joined", "srtla-reg-ngp": "no-group",
                    "srtla-reg-err": "error", "srtla-reg-nak": "rejected"}.get(classify(packet))
            if not kind:
                return reason
        if not reason and kind in self.drops:
            self.drops.remove(kind)
            reason = "injected"
        if kind == "created" and not reason:
            self.group = packet
        if kind == "joined" and not reason:
            self.registered.add(link)
        self.writer.writerow([round(t, 5), link, "up" if upstream else "down", kind, len(packet), reason])
        return reason


def wait_for_path(server, names, paths, epoch, budget):
    start = time.monotonic()
    stop = start + budget
    next_probe = start
    rounds = 0
    due = []
    sent = 0
    with ExitStack() as stack:
        ready = stack.enter_context(selectors.DefaultSelector())
        sockets = []
        for i in range(len(names)):
            sock = stack.enter_context(socket.socket(type=socket.SOCK_DGRAM))
            sock.connect(server)
            ready.register(sock, selectors.EVENT_READ, i)
            sockets.append(sock)
        while (now := time.monotonic()) < stop:
            if now >= next_probe:
                for i, path in enumerate(paths):
                    sent += 1
                    reason, delay, _ = path[True].send(now - epoch, 258 + 28)
                    if reason is None:
                        heapq.heappush(due, (now + delay, i, True))
                next_probe = now + (0.25, 0.5, 1)[min(rounds, 2)]
                rounds += 1
            while due and due[0][0] <= now:
                _, i, upstream = heapq.heappop(due)
                if not upstream:
                    return dict(link=names[i], probes=sent, wait_s=round(now - start, 4))
                try:
                    sockets[i].send(b"\x92\x01" + os.urandom(256))
                except OSError:
                    continue
            wake = min(next_probe, stop, due[0][0] if due else stop)
            for key, _ in ready.select(max(0, wake - now)):
                try:
                    reply = key.fileobj.recv(2048)
                except OSError:
                    continue
                if reply != b"\x92\x11":
                    continue
                i = key.data
                t = time.monotonic()
                reason, delay, _ = paths[i][False].send(t - epoch, 2 + 28)
                if reason is None:
                    heapq.heappush(due, (t + delay, i, False))
    return dict(link=None, probes=sent, wait_s=round(time.monotonic() - start, 4))
