import subprocess
import unittest
from pathlib import Path

DRIVER = Path(__file__).resolve().parents[1] / "scripts/run-iroh-release-gate.sh"
NO_LISTENER = "no longer runs the iroh phone listener"
NO_SWIFT_TRANSPORT = "CmuxIrohTransport, the Swift package its transport proofs tested, had no consumer and was deleted"


def run_driver(*args):
    return subprocess.run([str(DRIVER), *args], text=True, capture_output=True)


class IrohReleaseGatePlanTests(unittest.TestCase):
    """Every mode is refused with exit 2 before any build, simulator or
    credential work. The app-rpc modes paired the iOS app with the tagged Mac
    app's iroh phone listener, which the cmux-next Mac app removed (#43343);
    the transport modes ran CmuxIrohTransport's proofs, and that Swift package
    was deleted with both proof scripts (#60065)."""

    def test_app_rpc_modes_are_refused_with_one_message(self):
        for mode in ("automatic", "relay-only", "relay-expiry"):
            for extra in ([], ["--print-plan"], ["--skip-build", "--soak-profile", "basic"]):
                result = run_driver("--mode", mode, "--tag", "soki", *extra)
                self.assertEqual(result.returncode, 2, (mode, extra, result.stderr))
                self.assertIn(f"--mode {mode} has no target", result.stderr)
                self.assertIn(NO_LISTENER, result.stderr)
                self.assertEqual(result.stdout, "")

    def test_transport_modes_are_refused_with_one_message(self):
        # An app-rpc flag never makes a transport mode plan either: the mode's refusal is the only answer.
        for mode in ("direct-only", "private-path"):
            for extra in ([], ["--print-plan"], ["--skip-build", "--keep-simulator"], ["--production"],
                          ["--soak-profile", "basic"],
                          ["--simulator-id", "123e4567-e89b-42d3-a456-426614174000"],
                          ["--staging-base-url", "https://example.com"]):
                result = run_driver("--mode", mode, "--tag", "soki", *extra)
                self.assertEqual(result.returncode, 2, (mode, extra, result.stderr))
                self.assertIn(f"--mode {mode} has no target", result.stderr)
                self.assertIn(NO_SWIFT_TRANSPORT, result.stderr)
                self.assertEqual(result.stdout, "")


if __name__ == "__main__":
    unittest.main()
