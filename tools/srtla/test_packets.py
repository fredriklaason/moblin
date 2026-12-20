import csv
import io
import struct
import unittest
from collections import Counter

from packets import PacketTrace, missing_evidence, nak_ranges


class PacketTests(unittest.TestCase):
    def test_nak_index_ranges(self):
        packet = bytes(16) + struct.pack(">5I", 43, 0x80000000 | 50, 55, 62, 0x80000001)
        self.assertEqual(list(nak_ranges(packet, 40)), [(3, 3), (10, 15), (22, 22)])

    def test_repeated_retry_and_collision(self):
        log = io.StringIO()
        stats = Counter()
        trace = PacketTrace(log)
        trace.attempt(0, "wifi", 1, False, "blackout", stats)
        trace.attempt(0.1, "wifi", 1, True, "blackout", stats)
        trace.attempt(0.2, "cell", 1, True, None, stats)
        trace.attempt(0.3, "cell", 8193, True, None, stats)
        self.assertEqual(dict(stats), dict(retransmits=3, same_link=1, retry_drops=1, other_link=1))
        log.seek(0)
        self.assertEqual([r["event"] for r in csv.DictReader(log)], ["send", "retry", "retry", "retry"])

    def test_missing_evidence(self):
        ranges = io.StringIO("first,last\n1,6\n")
        events = io.StringIO()
        stats = Counter()
        trace = PacketTrace(events)
        trace.attempt(0, "a", 0, False, None, stats)
        trace.attempt(0, "a", 2, False, None, stats)
        trace.attempt(0, "a", 3, False, "lost", stats)
        trace.attempt(0, "a", 4, False, "blackout", stats)
        trace.attempt(0, "a", 5, False, "blackout", stats)
        trace.attempt(0, "a", 6, False, "blackout", stats)
        trace.nak(0.1, "b", bytes(16) + struct.pack(">II", 0x80000004, 6), 0)
        trace.attempt(0.2, "a", 5, True, "blackout", stats)
        trace.attempt(0.2, "b", 6, True, "overflow", stats)
        events.seek(0)
        self.assertEqual(missing_evidence(ranges, events), dict(
            no_attempt=1, accepted_by_relay=1, no_nak=1, no_retry=1, same_path_only=1, multiple_paths=1
        ))
