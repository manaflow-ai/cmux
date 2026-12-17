"""screen_share_pick_pair.py never hands a pair run a Mac under an exclusive lease (a 409 that left a pair unmeasured)."""
import importlib.util
import pathlib
import unittest

_spec = importlib.util.spec_from_file_location(
    "screen_share_pick_pair", pathlib.Path(__file__).with_name("screen_share_pick_pair.py"))
pp = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(pp)


def mac(*addrs, granted=True, online=True):
    return {"labels": ["measure"] + (["screen-eval-granted"] if granted else []), "online": online,
            "healthy": online, "addrs": ["100.64.0.77", *addrs]}


WORKERS = {
    "test-mac-1": mac("192.168.50.239"),
    "test-mac-2": mac("192.168.50.240"),
    "test-mac-3": mac("192.168.50.241"),
    "test-mac-4": mac("192.168.60.21"),
    "test-mac-5": mac("192.168.60.22"),
    "test-mac-6": mac("192.168.50.250", granted=False),
}


def lease(*hosts):
    return {"leases": [{"owner": "someone", "hosts": list(hosts), "until": "2030-01-01T00:00:00Z"}]}


class PickPair(unittest.TestCase):
    def test_a_free_asked_pair_is_kept(self):
        self.assertEqual(pp.pick(WORKERS, lease(), "test-mac-2", "test-mac-1")[:2], ("test-mac-2", "test-mac-1"))

    def test_a_leased_viewer_is_replaced_by_a_free_mac_on_the_hosts_lan(self):
        host, viewer, notes = pp.pick(WORKERS, lease("test-mac-1"), "test-mac-2", "test-mac-1")
        self.assertEqual((host, viewer), ("test-mac-2", "test-mac-3"))
        self.assertTrue(any("test-mac-1" in n and "leased" in n for n in notes))

    def test_a_leased_lan_moves_the_whole_pair_to_another_wired_lan(self):
        host, viewer, _ = pp.pick(WORKERS, lease("test-mac-1", "test-mac-2", "test-mac-3"), "test-mac-2", "test-mac-1")
        self.assertEqual({host, viewer}, {"test-mac-4", "test-mac-5"})

    def test_auto_picks_a_pair_on_one_lan_and_never_an_ungranted_mac(self):
        host, viewer, _ = pp.pick(WORKERS, lease(), "auto", "")
        self.assertNotEqual(host, viewer)
        self.assertTrue(pp.lans(WORKERS[host]) & pp.lans(WORKERS[viewer]))
        self.assertNotIn("test-mac-6", (host, viewer))

    def test_no_free_pair_says_why(self):
        host, viewer, notes = pp.pick(WORKERS, lease("test-mac-1", "test-mac-2", "test-mac-4"), "", "")
        self.assertEqual((host, viewer), (None, None))
        self.assertIn("share a LAN", notes[-1])


if __name__ == "__main__":
    unittest.main()
