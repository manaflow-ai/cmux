"""The pair job's clock and localnet probes dial the viewer's LAN address, not the relay's loopback.

Since the host half reaches the viewer through the rig's peer_relay, --peer-url is http://127.0.0.1:PORT.
The clock probe took its address from that URL, so it probed this Mac's own loopback, found no clock-serve,
and every pair run ended at its clock (exit 2, 2026-11-30). The pair script now passes --peer-lan-ip.
"""
import importlib.util
import subprocess
import sys
import types
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
VS = ROOT / 'cmux-tui/crates/cmux-rd-host/scripts/screen-share-vs.py'
PAIR = ROOT / 'scripts/measure/screen-share-vs-pair.sh'


def load():
    spec = importlib.util.spec_from_file_location('ssv_clock_lan', VS)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class ClockProbeLanIpTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.vs = load()

    def orch(self, url, lan_ip):
        o = self.vs.Orchestrator.__new__(self.vs.Orchestrator)
        o.a = types.SimpleNamespace(peer_lan_ip=lan_ip)
        o.viewer = types.SimpleNamespace(url=url)
        return o

    def test_the_lan_ip_wins_over_a_relay_url(self):
        self.assertEqual(self.orch('http://127.0.0.1:53709', '172.20.21.249').viewer_lan_ip(), '172.20.21.249')

    def test_with_no_lan_ip_the_peer_url_host_is_used(self):
        self.assertEqual(self.orch('http://172.20.21.249:4181', None).viewer_lan_ip(), '172.20.21.249')

    def test_a_loopback_viewer_address_fails_naming_the_flag(self):
        with self.assertRaisesRegex(RuntimeError, '--peer-lan-ip'):
            self.orch('http://127.0.0.1:53709', None).clock_once_tcp()

    def test_run_takes_peer_lan_ip(self):
        out = subprocess.run([sys.executable, '-I', str(VS), 'run', '--help'], capture_output=True, text=True)
        self.assertIn('--peer-lan-ip', out.stdout)

    def test_the_pair_script_passes_the_partner_ip(self):
        self.assertIn('--peer-lan-ip "$partner_ip"', PAIR.read_text())


if __name__ == '__main__':
    unittest.main()
