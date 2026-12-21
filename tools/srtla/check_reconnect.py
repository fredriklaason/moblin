import argparse
import select
import tempfile
from pathlib import Path

from swift_reconnect import supervisor


def expect_action(client, expected):
    output = client.process.stdout
    if not select.select([output], [], [], 2)[0] or output.readline() != expected + b"\n":
        raise RuntimeError(f"Expected {expected.decode()} from the Swift supervisor")


def expect_silence(client, seconds):
    if select.select([client.process.stdout, client.proxy], [], [], seconds)[0]:
        raise RuntimeError("Unexpected reconnect or UDP probe")


def disconnect(client):
    client.send(b"connected")
    client.send(b"disconnected")
    packet, address = client.proxy.recvfrom(2048)
    if len(packet) != 258 or packet[:2] != b"\x92\x01":
        raise RuntimeError("Expected REG2 probe")
    return address


def check(binary, rounds):
    with tempfile.TemporaryDirectory() as temp, supervisor(binary, Path(temp) / "probe.log") as client:
        client.proxy.settimeout(2)
        for index in range(rounds):
            old = disconnect(client)
            client.send(b"stop")
            expect_action(client, b"stopped")
            client.proxy.sendto(b"\x92\x11", old)
            expect_silence(client, 5.25 if index == 0 else 0.35)
            client.send(b"start")
            expect_action(client, b"started")
            current = disconnect(client)
            if current != old:
                client.proxy.sendto(b"\x92\x11", old)
            client.proxy.sendto(b"\x92\x02", current)
            expect_silence(client, 0.08)
            client.proxy.sendto(b"\x92\x11", current)
            client.proxy.sendto(b"\x92\x11", current)
            expect_action(client, b"reconnect")
            expect_silence(client, 0.35)
            client.send(b"stop")
            expect_action(client, b"stopped")
            client.send(b"start")
            expect_action(client, b"started")
    print(f"Passed {rounds} stop, stale reply and restart cycles over loopback UDP")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--binary", type=Path, default=Path(".build/release/Harness"))
    parser.add_argument("--rounds", type=int, default=5)
    args = parser.parse_args()
    if args.rounds < 1:
        parser.error("--rounds must be positive")
    check(args.binary.resolve(strict=True), args.rounds)
