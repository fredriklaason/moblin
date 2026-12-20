import csv
import io
import unittest

from hotspot import HotspotMonitor
from radio import Sample, Tether


def hop(name, t=0, rate=8, rtt=5):
    return Sample(t, name, rate, rate, rtt, 0, 0, 0, 1, 80)


class HotspotTests(unittest.TestCase):
    def monitor(self, wifi=None, cell=None):
        self.output = io.StringIO()
        tether = Tether(wifi or [hop("link.wifi")], cell or [hop("link", rtt=60)])
        return HotspotMonitor(tether, 7, self.output, 0)

    def sample(self, monitor, t):
        monitor.advance(t)
        return list(csv.DictReader(io.StringIO(self.output.getvalue())))[-1]

    def test_gateway_loss_masks_upstream_until_another_round_trip(self):
        monitor = self.monitor(wifi=[hop("link.wifi"), hop("link.wifi", 1, 0), hop("link.wifi", 2)])
        self.assertEqual(self.sample(monitor, 0)["wifi"], "unknown")
        self.assertEqual(self.sample(monitor, 0.1)["upstream"], "healthy")
        row = self.sample(monitor, 1.4)
        self.assertEqual((row["wifi"], row["upstream"]), ("down", "unknown"))
        self.assertEqual(self.sample(monitor, 2.2)["upstream"], "healthy")

    def test_cell_loss_with_healthy_local_link(self):
        monitor = self.monitor(cell=[hop("link", 0, 0), hop("link", 1, rtt=210)])
        row = self.sample(monitor, 0.6)
        self.assertEqual((row["wifi"], row["upstream"]), ("healthy", "down"))
        self.assertEqual(self.sample(monitor, 1.5)["upstream"], "slow")

    def test_downstream_packet_waiting_for_cellular_does_not_block_gateway(self):
        monitor = self.monitor()
        monitor.packet(0.01, ("link", False), 1024)
        monitor.packet(0.4, ("link.wifi", False), 1024)
        monitor.packet(0.02, ("link.wifi", True), 1024)
        row = self.sample(monitor, 0.3)
        self.assertLess(float(row["local_rtt_ms"]), 8)
        self.assertEqual(row["upstream"], "healthy")

    def test_queue_backlog_is_visible(self):
        monitor = self.monitor()
        for _ in range(60):
            monitor.packet(0.099, ("link.wifi", True), 1200)
        self.assertEqual(self.sample(monitor, 0.2)["wifi"], "slow")
