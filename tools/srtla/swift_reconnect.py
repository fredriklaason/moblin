import heapq
import selectors
import socket
import subprocess
import time
from contextlib import ExitStack, contextmanager


@contextmanager
def supervisor(binary, log):
    with socket.socket(type=socket.SOCK_DGRAM) as proxy, log.open("wb") as errors:
        proxy.bind(("127.0.0.1", 0))
        cmd = [binary, "reconnect", str(proxy.getsockname()[1])]
        with subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=errors) as proc:
            try:
                yield SwiftReconnect(proc, proxy)
            finally:
                proc.stdin.close()
                try:
                    proc.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait()
                if proc.returncode:
                    raise RuntimeError(f"Swift supervisor exited {proc.returncode}, see {log}")


class SwiftReconnect:
    def __init__(self, process, proxy):
        self.process = process
        self.proxy = proxy

    def send(self, message):
        self.process.stdin.write(message + b"\n")
        self.process.stdin.flush()

    def wait(self, server, names, paths, epoch, budget):
        start = time.monotonic()
        stop = start + budget
        sent = 0
        first = None
        due = []
        client = None
        with ExitStack() as stack:
            ready = stack.enter_context(selectors.DefaultSelector())
            ready.register(self.process.stdout, selectors.EVENT_READ, "action")
            ready.register(self.proxy, selectors.EVENT_READ, "probe")
            sockets = []
            for index in range(len(names)):
                sock = stack.enter_context(socket.socket(type=socket.SOCK_DGRAM))
                sock.connect(server)
                ready.register(sock, selectors.EVENT_READ, index)
                sockets.append(sock)
            self.send(b"disconnected")
            while (now := time.monotonic()) < stop:
                while due and due[0][0] <= now:
                    _, index, upstream, packet = heapq.heappop(due)
                    if upstream:
                        sockets[index].send(packet)
                    else:
                        self.proxy.sendto(packet, client)
                        first = first or names[index]
                wake = min(stop, due[0][0]) if due else stop
                for key, _ in ready.select(max(0, wake - now)):
                    now = time.monotonic()
                    if key.data == "action":
                        if key.fileobj.readline() != b"reconnect\n":
                            raise RuntimeError("Missing Swift reconnect decision")
                        return dict(link=first, probes=sent, wait_s=round(now - start, 4), decision="swift")
                    upstream = key.data == "probe"
                    if upstream:
                        packet, client = self.proxy.recvfrom(2048)
                        if packet[:2] != b"\x92\x01" or len(packet) != 258:
                            raise ValueError("Invalid Swift probe")
                        sent += len(names)
                    else:
                        packet = key.fileobj.recv(2048)
                    for index in range(len(names)) if upstream else [key.data]:
                        reason, delay, _ = paths[index][upstream].send(now - epoch, len(packet) + 28)
                        if reason is None:
                            heapq.heappush(due, (now + delay, index, upstream, packet))
        if budget >= 5.5:
            raise TimeoutError("Swift supervisor did not reconnect")
        return dict(link=first, probes=sent, wait_s=round(time.monotonic() - start, 4), decision="trace-ended")
