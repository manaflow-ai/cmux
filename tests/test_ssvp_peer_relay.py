"""The pair host half dials the viewer half through the rig's peer_relay child.

macOS Local Network privacy gives a fleet step's own python EHOSTUNREACH to a LAN address (2026-11-29: the host
half "SSVP peer http://VIEWER:4181 out=... [Errno 65] No route to host" while its viewer half served), while
CmuxScreenEvalLauncher.app holds the grant and the rig runs inside it. The rig's `peer_relay` starts
`screen-share-vs.py peer-relay` as its own child, so the dial carries the launcher's grant; the step reaches it
on 127.0.0.1. This runs a real rig, relay and peer-serve on loopback.
"""
import json
import os
import socket
import subprocess
import sys
import tempfile
import time
import unittest
import urllib.error
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
VS = ROOT / 'cmux-tui/crates/cmux-rd-host/scripts/screen-share-vs.py'
PAIR = ROOT / 'scripts/measure/screen-share-vs-pair.sh'
TOKEN = 'ab' * 32


def free_port():
    with socket.socket() as s:
        s.bind(('127.0.0.1', 0))
        return s.getsockname()[1]


def post(url, body, timeout=20):
    req = urllib.request.Request(url, data=json.dumps(body).encode(), method='POST',
                                 headers={'X-Eval-Token': TOKEN, 'Content-Type': 'application/json'})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read() or b'{}')


class PeerRelayTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name) / 'rig'
        self.procs = []
        self.rig = self.spawn('rig', '--root', str(self.root))
        sock = self.root / 'state/rig.sock'
        for _ in range(100):
            if sock.exists():
                break
            time.sleep(0.05)
        self.assertTrue(sock.exists(), 'the rig listens')

    def tearDown(self):
        subprocess.run([sys.executable, '-I', str(VS), 'rig-call', '--root', str(self.root), '{"cmd": "quit"}'],
                       capture_output=True, timeout=20)
        for p in self.procs:
            if p.poll() is None:
                p.terminate()
            p.wait(timeout=10)
        self.tmp.cleanup()

    def spawn(self, *argv):
        p = subprocess.Popen([sys.executable, '-I', str(VS), *argv], stdout=subprocess.PIPE,
                             stderr=subprocess.STDOUT, text=True)
        self.procs.append(p)
        return p

    def rig_call(self, req):
        out = subprocess.run([sys.executable, '-I', str(VS), 'rig-call', '--root', str(self.root), json.dumps(req)],
                             capture_output=True, text=True, timeout=30).stdout
        return json.loads(out)

    def test_run_and_done_reach_peer_serve_through_the_rig(self):
        port = free_port()
        token = Path(self.tmp.name) / 'token'
        token.write_text(TOKEN + '\n')
        serve = self.spawn('peer-serve', '--bind', '127.0.0.1', '--port', str(port), '--token-file', str(token),
                           '--hold-s', '120')
        self.assertIn('listening', serve.stdout.readline())
        relay = self.rig_call({'cmd': 'peer_relay', 'to': f'http://127.0.0.1:{port}'})
        self.assertTrue(relay['ok'], relay)
        url = f'http://127.0.0.1:{relay["port"]}'
        self.assertEqual(post(url + '/run', {'cmd': 'echo relayed', 'timeout': 10})['out'], 'relayed\n')
        post(url + '/done', {})
        self.assertEqual(serve.wait(timeout=10), 0)
        self.assertTrue(self.rig_call({'cmd': 'ping'})['ok'], 'the rig still answers with the relay running')

    def test_a_legs_stop_leaves_the_relay_for_the_next_leg(self):
        port = free_port()
        token = Path(self.tmp.name) / 'token'
        token.write_text(TOKEN + '\n')
        serve = self.spawn('peer-serve', '--bind', '127.0.0.1', '--port', str(port), '--token-file', str(token),
                           '--hold-s', '120')
        self.assertIn('listening', serve.stdout.readline())
        relay = self.rig_call({'cmd': 'peer_relay', 'to': f'http://127.0.0.1:{port}'})
        self.assertTrue(relay['ok'], relay)
        url = f'http://127.0.0.1:{relay["port"]}'
        for leg in ('key', 'click', 'scroll', 'clipboard'):
            self.assertEqual(post(url + '/run', {'cmd': f'echo {leg}', 'timeout': 10})['out'], f'{leg}\n', leg)
            self.assertTrue(self.rig_call({'cmd': 'stop'})['ok'], 'the leg ends with the rig stop')
        post(url + '/done', {})
        self.assertEqual(serve.wait(timeout=10), 0)

    def test_an_unreachable_viewer_is_a_502_naming_the_error(self):
        relay = self.rig_call({'cmd': 'peer_relay', 'to': f'http://127.0.0.1:{free_port()}'})
        self.assertTrue(relay['ok'], relay)
        with self.assertRaises(urllib.error.HTTPError) as cm:
            post(f'http://127.0.0.1:{relay["port"]}/run', {'cmd': 'true', 'timeout': 5})
        self.assertEqual(cm.exception.code, 502)
        self.assertIn('Connection refused', cm.exception.read().decode())

    def test_the_relay_forwards_only_to_a_lan_address(self):
        for to in ('http://8.8.8.8:4181', 'http://example.com:4181', 'file:///etc/passwd', 'http://10.0.0.1:0'):
            reply = self.rig_call({'cmd': 'peer_relay', 'to': to})
            self.assertFalse(reply['ok'], to)

    def test_the_pair_host_half_dials_through_the_relay(self):
        text = PAIR.read_text()
        wait = text.index('# The viewer half starts with its step')
        self.assertLess(text.index('screen-stream-eval.sh "rig=$rig_root"'), wait, 'the rig starts before the dial')
        self.assertIn('\\"cmd\\": \\"peer_relay\\"', text)
        self.assertIn('url="http://127.0.0.1:$relay_port"', text)
        self.assertLess(text.index('viewer_done  # the viewer half ends now'), text.index('\nrig_quit\n'),
                        '/done goes through the relay before the rig quits')


if __name__ == '__main__':
    unittest.main()
