import csv
import io
import socket
import tempfile
import time
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch

from reconnect import Disconnect, recover
from setup_events import SetupEvents, wait_for_path


class SetupTests(unittest.TestCase):
    def test_loss_targets_one_direction_and_preserves_existing_drops(self):
        log = io.StringIO()
        events = SetupEvents(log, ["conclusion-reply"])
        packet = b"\x80\x00" + bytes(34) + b"\xff" * 4 + bytes(24)
        self.assertIsNone(events.observe(0, "a", True, packet, None))
        self.assertEqual(events.observe(1, "b", False, packet, "lost"), "lost")
        self.assertEqual(events.observe(2, "b", False, packet, None), "injected")
        self.assertIsNone(events.observe(3, "a", False, packet, None))
        log.seek(0)
        rows = list(csv.DictReader(log))
        self.assertEqual([row["drop"] for row in rows], ["", "lost", "injected", ""])
        self.assertEqual(rows[0]["message"], "conclusion")

    def test_join_only_after_group_reply_and_confirmation(self):
        events = SetupEvents(io.StringIO(), ["created", "join", "joined"])
        group = b"\x92\x01" + bytes(256)
        self.assertEqual(events.observe(0, "a", False, group, None), "injected")
        self.assertIsNone(events.observe(1, "b", True, group, None))
        self.assertIsNone(events.observe(2, "a", False, group, None))
        self.assertEqual(events.observe(3, "b", True, group, None), "injected")
        self.assertEqual(events.observe(4, "a", False, b"\x92\x02", None), "injected")
        self.assertFalse(events.registered)
        self.assertIsNone(events.observe(5, "a", False, b"\x92\x02", None))
        self.assertEqual(events.registered, {"a"})

    def test_probe_needs_a_real_reply_and_a_working_return_path(self):
        with socket.socket(type=socket.SOCK_DGRAM) as peer, ThreadPoolExecutor(1) as pool:
            peer.bind(("127.0.0.1", 0))
            peer.settimeout(2)

            def respond():
                for reply in (b"\x92\x10", b"\x92\x11", b"\x92\x11"):
                    packet, source = peer.recvfrom(1024)
                    self.assertEqual((packet[:2], len(packet)), (b"\x92\x01", 258))
                    peer.sendto(reply, source)

            future = pool.submit(respond)
            up, down = Mock(), Mock()
            up.send.return_value = (None, 0, 0)
            down.send.side_effect = [("lost", 0, 0), (None, 0, 0)]
            result = wait_for_path(peer.getsockname(), ["wifi"], [(down, up)], time.monotonic(), 2)
            future.result()
            self.assertEqual((result["link"], result["probes"]), ("wifi", 3))
            self.assertEqual(down.send.call_count, 2)

    def test_probes_give_up_when_all_links_are_down(self):
        up = Mock()
        up.send.return_value = ("blackout", 0, 0)
        result = wait_for_path(("127.0.0.1", 12345), ["a"], [(None, up)], time.monotonic(), 0.02)
        self.assertIsNone(result["link"])
        self.assertEqual(result["probes"], 1)

    def test_healthy_media_cannot_pass_an_expiry_that_never_happened(self):
        with tempfile.TemporaryDirectory() as temp:
            args = SimpleNamespace(seconds=6, out=Path(temp), retry_delay=None, rebind=None)
            ticks = {i: i / 30 + 1 for i in range(180)}
            report = dict(expire_group=0.01)
            with patch("reconnect.measure", return_value=ticks):
                result = recover(args, {}, report, [], Mock(return_value=dict(sent=12, received=12)))
            self.assertEqual(result, 1)
            self.assertFalse(report["recovered"])

    def test_probe_wait_replaces_fixed_delay_and_untriggered_faults_fail(self):
        with tempfile.TemporaryDirectory() as temp:
            args = SimpleNamespace(seconds=6, out=Path(temp), retry_delay=None, rebind=None)
            error = Disconnect("expired")
            error.at = 1
            error.path = dict(wait_s=0.25, link="a", probes=2)
            transport = Mock(side_effect=[error, dict(sent=12, received=12)])
            ticks = {i: i / 30 + 1 for i in range(60, 180)}
            report = dict(smart_reconnect=True, drop_setup=["probe"])
            with patch("reconnect.time.sleep") as sleep, patch("reconnect.measure", side_effect=[{}, ticks]):
                self.assertEqual(recover(args, {}, report, [], transport), 1)
                sleep.assert_called_once_with(0)
            self.assertEqual(report["pending_drops"], ["probe"])
            self.assertEqual(report["attempts"][0]["path_probe"], error.path)
