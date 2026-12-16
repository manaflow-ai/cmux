"""MACHINE_CHANNEL_ROLL (#64621), IMAGE_ROLL_ON_X86_64: the Cloud VM image roll is requested once the x86_64 machine
build is pointed, never behind a Mac, aarch64, Windows or publish leg (the image lock pins x86_64 musl only)."""
import pathlib
import unittest

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[1]
NOT_CONSUMED = (
    "build", "build-darwin-fallback", "darwin-fallback-plan", "build-aarch64", "point-linux", "build-windows", "publish",
)


class MachineRollRequest(unittest.TestCase):
    def setUp(self):
        self.jobs = yaml.safe_load((ROOT / ".github/workflows/cmux-machine-channel.yml").read_text())["jobs"]

    def test_the_roll_is_requested_once_the_x86_64_machine_build_is_pointed(self):
        job = self.jobs["request-image-roll"]
        self.assertEqual(job["needs"], ["point-x86_64"])
        self.assertIn("point-x86_64.result == 'success'", job["if"])
        self.assertIn("refs/heads/feat-cmux-next", job["if"])

    def test_no_leg_the_image_does_not_consume_gates_the_request(self):
        # Transitively too: point-x86_64 itself must not wait on aarch64 or a Mac leg.
        seen, todo = set(), list(self.jobs["request-image-roll"]["needs"])
        while todo:
            name = todo.pop()
            if name in seen:
                continue
            seen.add(name)
            needs = self.jobs[name].get("needs", [])
            todo.extend([needs] if isinstance(needs, str) else needs)
        for name in NOT_CONSUMED:
            self.assertNotIn(name, seen)

    def test_point_x86_64_hands_the_roll_the_commit_it_pointed(self):
        job = self.jobs["point-x86_64"]
        self.assertEqual(job["outputs"]["commit"], "${{ steps.point.outputs.commit }}")

    def test_it_dispatches_the_roll_for_the_commit_it_pointed(self):
        # TWIN_NO_WAITER: point-x86_64 may point a newer twin of this commit; the roll follows it, else this commit.
        text = yaml.safe_dump(self.jobs["request-image-roll"])
        self.assertIn("cloud-vm-image-roll.yml", text)
        self.assertIn('commit="$COMMIT"', text)
        self.assertIn("COMMIT: ${{ needs.point-x86_64.outputs.commit || github.sha }}", text)

    def test_the_image_lock_pins_only_the_x86_64_musl_programs(self):
        pin = (ROOT / "images/cmux-vm/pin-cmux-tui.ts").read_text()
        self.assertIn('const TARGET = "x86_64-unknown-linux-musl"', pin)


if __name__ == "__main__":
    unittest.main()
