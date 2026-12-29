"""scripts/ci/fleet_config.py: the controller default and host names comes from private config, never from source."""
import json
import shutil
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
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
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


class ReleaseCacheOfTheNamedController(Default):
    """swiftpm_prefetch_binary_artifacts.py: the nightly's Release build sets no CMUX_CI_GITHUB_RELEASE_PROXY, so a new
    CCmuxAppFFI zip came from GitHub alone (260-301 s on a slow download). Unset reads the host's controller."""

    URL = "https://github.com/getsentry/sentry-cocoa/releases/download/9.28.0/Sentry.xcframework.zip"
    ROUTE = "/v1/github-release/getsentry/sentry-cocoa/9.28.0/Sentry.xcframework.zip"

    def setUp(self):
        super().setUp()
        import swiftpm_prefetch_binary_artifacts as prefetch
        self.prefetch = prefetch

    def test_unset_reads_the_named_controller_never_the_public_listener(self):
        env = self.env(FLEET_REGISTRY=str(self.tmp / "none.json"))
        self.assertIsNone(self.prefetch.release_proxy_url(self.URL, env))
        client = self.home / fc.CLIENT_JSON
        client.parent.mkdir(parents=True)
        client.write_text(json.dumps({"controller": "http://client.example:3/"}))
        self.assertEqual(self.prefetch.release_proxy_url(self.URL, env), "http://client.example:3" + self.ROUTE)

    def test_set_wins_and_empty_or_off_is_no_proxy(self):
        env = self.env(CMUX_FLEET_CONTROLLER="http://ctl.example:1")
        self.assertEqual(self.prefetch.release_proxy_url(self.URL, env), "http://ctl.example:1" + self.ROUTE)
        self.assertEqual(self.prefetch.release_proxy_url(self.URL, {**env, "CMUX_CI_GITHUB_RELEASE_PROXY": "http://p.example/x/"}),
                         "http://p.example/x" + self.ROUTE[len("/v1/github-release"):])
        for off in ("", "off"):
            self.assertIsNone(self.prefetch.release_proxy_url(self.URL, {**env, "CMUX_CI_GITHUB_RELEASE_PROXY": off}))


if __name__ == "__main__":
    unittest.main()
