import csv
import json
import selectors
import socket
import tempfile
import unittest
from pathlib import Path

from rebind import Event, Rebinder, classify, parse, registrations, unavailable


def local_ipv4():
    try:
        addresses = socket.gethostbyname_ex(socket.gethostname())[2]
    except OSError:
        addresses = []
    for address in addresses:
        if not address.startswith(("127.", "0.")) and not unavailable([Event(0, "a", address)]):
            return address
    with socket.socket(type=socket.SOCK_DGRAM) as probe:
        try:
            probe.connect(("192.0.2.1", 9))
        except OSError:
            return None
        address = probe.getsockname()[0]
    return None if address.startswith(("127.", "0.")) else address


class Clock:
    def __init__(self):
        self.now = 100.0

    def __call__(self):
        return self.now


class ParseTests(unittest.TestCase):
    def test_names_indexes_and_addresses_are_sorted(self):
        events = parse(["6:b,2.5:0", "4:wifi@127.0.0.1"], ["a", "b", "wifi"])
        self.assertEqual(events, [Event(2.5, "a"), Event(4.0, "wifi", "127.0.0.1"), Event(6.0, "b")])

    def test_rejects_malformed_and_unknown(self):
        cases = [["a:3"], ["3:c"], ["3:4"], ["3:a@::1"], ["3:a@224.0.0.1"], ["3:a@0.0.0.0"], ["3:a@169.254.1.1"],
                 ["3:a@host"], ["-1:a"]]
        for specs in cases:
            with self.subTest(specs=specs), self.assertRaises(ValueError):
                parse(specs, ["a", "b"])

    def test_unassigned_loopback_alias_is_reported(self):
        problems = unavailable([Event(1, "a", "127.0.0.1"), Event(2, "a", "127.0.0.2")])
        self.assertNotIn("127.0.0.1", " ".join(problems))
        with socket.socket(type=socket.SOCK_DGRAM) as probe:
            try:
                probe.bind(("127.0.0.2", 0))
                self.assertEqual(problems, [])
            except OSError:
                self.assertEqual(len(problems), 1)
                self.assertTrue(problems[0].startswith("127.0.0.2: "))


class PacketTests(unittest.TestCase):
    def test_classify(self):
        self.assertEqual(classify(bytes(16)), "srt-data")
        self.assertEqual(classify(b"\x80\x02" + bytes(14)), "srt-ack")
        self.assertEqual(classify(b"\x92\x02"), "srtla-reg3")
        self.assertEqual(classify(b"\x92\x11"), "srtla-reg-ngp")
        self.assertEqual(classify(b"\x90\x00" + bytes(8)), "srtla-keepalive")
        self.assertEqual(classify(b"\x80"), "short")

    def test_receiver_log(self):
        text = ("127.0.0.1:5000: group 0x1 registered\n"
                "127.0.0.1:5001 (group 0x1): connection registration\n"
                "127.0.0.1:5001 (group 0x1): connection removed (timed out)\n"
                "10.0.0.2:5001 (group 0x1): connection registration\n")
        self.assertEqual(registrations(text), {
            "127.0.0.1:5001": ["connection registration", "connection removed (timed out)"],
            "10.0.0.2:5001": ["connection registration"]})


class RebinderTests(unittest.TestCase):
    def setUp(self):
        self.receiver = socket.socket(type=socket.SOCK_DGRAM)
        self.receiver.bind(("127.0.0.1", 0))
        self.receiver.settimeout(2)
        self.selector = selectors.DefaultSelector()
        self.clock = Clock()

    def tearDown(self):
        self.receiver.close()
        self.selector.close()

    def make(self, events):
        rebinder = Rebinder(events, ["a", "b"], self.selector, self.receiver.getsockname(), self.clock)
        self.addCleanup(rebinder.close)
        return rebinder

    def deliver(self, rebinder, payload, destination):
        self.receiver.sendto(payload, destination)
        keys = self.selector.select(2)
        self.assertEqual(len(keys), 1)
        return rebinder.read(keys[0][0].fileobj)

    def test_new_port_carries_traffic_and_old_port_is_stale(self):
        rebinder = self.make([Event(1, "a")])
        rebinder.send(0, b"\x92\x01")
        _, before = self.receiver.recvfrom(2048)
        rebinder.tick(None)
        rebinder.tick(self.clock.now)
        self.assertEqual(rebinder.fired, [])
        self.clock.now += 1.25
        rebinder.tick(self.clock.now - 1.25)
        self.assertEqual(len(rebinder.fired), 1)
        rebinder.send(0, b"\x92\x01")
        _, after = self.receiver.recvfrom(2048)
        self.assertEqual(after[0], before[0])
        self.assertNotEqual(after[1], before[1])
        self.assertEqual(rebinder.fired[0]["old_port"], before[1])
        self.assertEqual(rebinder.fired[0]["new_port"], after[1])
        self.assertIsNone(self.deliver(rebinder, b"\x80\x02" + bytes(14), before))
        self.assertEqual(self.deliver(rebinder, b"\x92\x11", after), (0, b"\x92\x11"))
        self.clock.now += 0.5
        index, packet = self.deliver(rebinder, b"\x92\x02", after)
        self.assertEqual((index, packet), (0, b"\x92\x02"))
        new = rebinder.paths[-1]
        self.assertEqual((new["first_receiver_type"], new["rejections"]), ("srtla-reg-ngp", 1))
        self.assertEqual((new["recognized_type"], new["recognized_after_ms"]), ("srtla-reg3", 500.0))
        old = rebinder.paths[0]
        self.assertEqual((old["stale_packets"], old["retired_s"]), (1, 1.25))
        self.assertEqual(rebinder.summary(), dict(scheduled=1, fired=1, recognized=1, max_recognized_after_ms=500.0,
                                                  stale_packets=1, rejections=1))

    def test_retry_uses_the_current_address_without_replaying_old_events(self):
        plan = [Event(2, "a", "127.0.0.1"), Event(5, "a"), Event(12, "b")]
        rebinder = Rebinder(plan, ["a", "b"], self.selector, self.receiver.getsockname(), self.clock, resume=10)
        self.addCleanup(rebinder.close)
        rebinder.tick(self.clock.now - 10)
        self.assertEqual(rebinder.fired, [])
        self.assertEqual(rebinder.events, plan[-1:])
        rebinder.tick(self.clock.now - 13)
        self.assertEqual(rebinder.summary()["fired"], 1)
        self.assertEqual(rebinder.fired[0]["link"], "b")

    def test_unrecognized_rebind_fails_summary(self):
        rebinder = self.make([Event(1, "b"), Event(30, "a")])
        self.clock.now += 2
        rebinder.tick(self.clock.now - 2)
        self.assertEqual(rebinder.summary()["recognized"], 0)
        self.assertEqual(rebinder.summary()["scheduled"], 2)
        self.assertEqual([path["link"] for path in rebinder.paths], ["a", "b", "b"])

    def test_export(self):
        rebinder = self.make([Event(0, "a")])
        rebinder.tick(self.clock.now)
        port = rebinder.paths[-1]["port"]
        with tempfile.TemporaryDirectory() as folder:
            log = Path(folder) / "belabox.log"
            log.write_text(f"127.0.0.1:{port} (group 0x1): connection registration\n")
            rebinder.export(Path(folder), log)
            with (Path(folder) / "rebind.csv").open() as file:
                rows = list(csv.DictReader(file))
            report = json.loads((Path(folder) / "rebind.json").read_text())
        self.assertEqual(rows[-1]["receiver_log"], "connection registration")
        self.assertEqual(report["events"][0]["new_port"], port)
        self.assertEqual(report["summary"]["fired"], 1)

    def test_on_host_ipv4_source_reaches_loopback_receiver(self):
        address = local_ipv4()
        if address is None or unavailable([Event(0, "a", address)]):
            self.skipTest("No non-loopback IPv4 address can receive local UDP replies")
        rebinder = self.make([Event(0, "a", address)])
        rebinder.tick(self.clock.now)
        rebinder.send(0, b"\x92\x01")
        _, source = self.receiver.recvfrom(2048)
        self.assertEqual(source[0], address)
        self.assertEqual(rebinder.paths[-1]["address"], address)
        self.assertEqual(self.deliver(rebinder, b"\x90\x00" + bytes(8), source), (0, b"\x90\x00" + bytes(8)))
        self.assertEqual(rebinder.paths[-1]["recognized_type"], "srtla-keepalive")


if __name__ == "__main__":
    unittest.main()
