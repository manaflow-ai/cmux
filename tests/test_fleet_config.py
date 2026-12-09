"""scripts/ci/fleet_config.py: the controller default and host names comes from private config, never from source."""
import json
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import fleet_config as fc  # noqa: E402


class Default(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.home = self.tmp / "home"
        self.home.mkdir()
        patcher = mock.patch.object(fc, "WORKER_ENV", self.tmp / "worker.env")
        patcher.start()
        self.addCleanup(patcher.stop)

    def env(self, **extra):
        return {"HOME": str(self.home), **extra}

    def test_the_environment_goes_first(self):
        self.assertEqual(fc.controller(self.env(CMUX_FLEET_CONTROLLER="http://ctl.example:1/")), "http://ctl.example:1")
        self.assertEqual(fc.controller(self.env(CMUX_CI_CONTROLLER="http://a.example:1", CMUX_FLEET_CONTROLLER="http://b.example:1")),
                         "http://a.example:1")

    def test_the_worker_env_then_the_client_then_the_registry(self):
        reg = self.tmp / "reg.json"
        reg.write_text(json.dumps({"machines": {"ctl-host": {"controller_api": {"url": "http://reg.example:2"}}}}))
        self.assertEqual(fc.controller(self.env(FLEET_REGISTRY=str(reg))), "http://reg.example:2")
        client = self.home / fc.CLIENT_JSON
        client.parent.mkdir(parents=True)
        client.write_text(json.dumps({"controller": "http://client.example:3/"}))
        self.assertEqual(fc.controller(self.env(FLEET_REGISTRY=str(reg))), "http://client.example:3")
        (self.tmp / "worker.env").write_text("X=1\nCMUX_CI_CONTROLLER=http://worker.example:4\n")
        self.assertEqual(fc.controller(self.env(FLEET_REGISTRY=str(reg))), "http://worker.example:4")

    def test_nothing_configured_is_the_public_listener(self):
        self.assertEqual(fc.controller(self.env(FLEET_REGISTRY=str(self.tmp / "none.json"))), fc.PUBLIC)

    def test_a_malformed_source_is_skipped(self):
        client = self.home / fc.CLIENT_JSON
        client.parent.mkdir(parents=True)
        client.write_text("{not json")
        self.assertEqual(fc.controller(self.env(CMUX_CI_CONTROLLER="not a url", FLEET_REGISTRY="/nonexistent")), fc.PUBLIC)


    def test_host_names_come_from_the_registry(self):
        reg = self.tmp / "reg.json"
        reg.write_text(json.dumps({"machines": {"his-mac": {"owner": "leo"}, "mini-a": {"owner": "team"}}}))
        env = self.env(FLEET_REGISTRY=str(reg))
        self.assertEqual(fc.names(env), {"his-mac", "mini-a"})
        self.assertEqual(fc.personal_hosts(env), {"his-mac"})
        self.assertEqual(fc.personal_hosts(self.env(FLEET_REGISTRY="/nonexistent")), frozenset())


if __name__ == "__main__":
    unittest.main()
