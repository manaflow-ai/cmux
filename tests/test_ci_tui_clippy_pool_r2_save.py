"""cmux-tui-spec.yml's clippy job saves the base's build to R2 from a linked pool warm target, read-only.

Pull request clippy on a cmux-linux runner outside the pool (ovh-*) restores the base's build from R2
(cmux-tui-spec-clippy-cargo-v2-*). Base runs land on cmux-runner-pool-* and link the slot's own tree, and the
strip and the save were gated on that link being absent, so no base run ever wrote the key and every such pull
request built cold into its 40-minute budget: "r2-cache: no entry for cmux-tui-spec-clippy-cargo-v2-641812fe-..."
(job 149806967401, 2026-12-11; base jobs 149954566173 and 149956628338 linked the pool tree and saved nothing).

The base now saves from a hardlinked snapshot of the linked tree and strips the snapshot, never the slot's tree
(the next run on the slot reuses its workspace output). Pull requests never save.
"""

from __future__ import annotations

import json
import os
import pathlib
import shutil
import subprocess
import tempfile
import unittest

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/cmux-tui-spec.yml"


def clippy_steps() -> list[dict]:
    return yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]["clippy"]["steps"]


def step_id(steps: list[dict], wanted: str) -> tuple[int, dict]:
    for index, item in enumerate(steps):
        if item.get("id") == wanted:
            return index, item
    raise AssertionError(f"no step with id {wanted}")


def named(steps: list[dict], wanted: str) -> tuple[int, dict]:
    for index, item in enumerate(steps):
        if item.get("name") == wanted:
            return index, item
    raise AssertionError(f"no step named {wanted}")


class ClippyPoolR2SaveTest(unittest.TestCase):
    def setUp(self) -> None:
        self.steps = clippy_steps()
        _, self.strip = step_id(self.steps, "r2-cargo-strip")

    def test_linked_base_run_saves(self) -> None:
        self.assertNotIn("pool-link", self.strip["if"])
        _, save = named(self.steps, "Save the cargo build to R2")
        self.assertIn("steps.r2-cargo-strip.outcome == 'success'", save["if"])
        self.assertIn("steps.r2-cargo-strip.outputs.target-path", save["with"]["path"])

    def test_pull_requests_never_save(self) -> None:
        condition = self.strip["if"]
        self.assertIn("github.ref == 'refs/heads/feat-cmux-next'", condition)
        self.assertIn("(github.event_name == 'push' || (github.event_name == 'workflow_dispatch'", condition)
        self.assertNotIn("pull_request", condition)
        for name in ("Save the cargo build to R2", "Save the cargo registry to R2"):
            self.assertIn("steps.r2-cargo-strip.outcome == 'success'", named(self.steps, name)[1]["if"], name)

    def test_snapshot_removed_before_the_pool_tree_is_recorded(self) -> None:
        index, cleanup = named(self.steps, "Remove the temporary clippy target snapshot")
        self.assertIn("always()", cleanup["if"])
        self.assertIn("steps.r2-cargo-strip.outputs.snapshot-path != ''", cleanup["if"])
        self.assertGreater(index, named(self.steps, "Save the cargo build to R2")[0])
        self.assertLess(index, named(self.steps, "Release the pool warm clippy target")[0])

    def run_strip(self, repo: pathlib.Path, linked: bool) -> tuple[pathlib.Path, pathlib.Path, dict[str, str]]:
        checkout = repo / "cmux-tui/target"
        tree = repo / "pool/target" if linked else checkout
        profile = tree / "debug"
        for path in (".fingerprint/workspace-123/lib.json", "deps/libworkspace-123.rlib",
                     "deps/libdependency-123.rlib", "incremental/session/object.o"):
            dest = profile / path
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.write_text(path)
        if linked:
            checkout.parent.mkdir(parents=True)
            checkout.symlink_to(tree, target_is_directory=True)
        (repo / "cmux-tui/Cargo.toml").write_text("")
        script = repo / "scripts/ci/cargo_target_strip.py"
        script.parent.mkdir(parents=True)
        shutil.copyfile(ROOT / "scripts/ci/cargo_target_strip.py", script)
        metadata = json.dumps({"packages": [{"name": "workspace", "targets": []}]})
        cargo = repo / "bin/cargo"
        cargo.parent.mkdir()
        cargo.write_text("#!/bin/sh\ncat <<'METADATA'\n" + metadata + "\nMETADATA\n")
        cargo.chmod(0o755)
        temp = repo / "temp"
        temp.mkdir()
        registry = repo / "registry"
        (registry / "src").mkdir(parents=True)
        output = repo / "output"
        subprocess.run(
            ["bash", "-c", self.strip["run"]], cwd=repo, check=True, capture_output=True, text=True,
            env={**os.environ, "PATH": str(cargo.parent) + os.pathsep + os.environ["PATH"], "RUNNER_TEMP": str(temp),
                 "GITHUB_OUTPUT": str(output), "GITHUB_STEP_SUMMARY": str(repo / "summary"), "REGISTRY": str(registry)},
        )
        outputs = dict(line.split("=", 1) for line in output.read_text().splitlines())
        return tree, profile, outputs

    def test_strip_leaves_the_linked_pool_tree_whole(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            repo = pathlib.Path(folder)
            tree, profile, outputs = self.run_strip(repo, linked=True)
            snapshot = repo / outputs["target-path"]
            self.assertEqual(outputs.get("snapshot-path"), str(snapshot))
            self.assertFalse(snapshot.is_symlink())
            self.assertNotEqual(snapshot.resolve(), tree.resolve())
            for kept in ("deps/libworkspace-123.rlib", ".fingerprint/workspace-123/lib.json",
                         "incremental/session/object.o", "deps/libdependency-123.rlib"):
                self.assertTrue((profile / kept).is_file(), kept)
            self.assertFalse((snapshot / "debug/deps/libworkspace-123.rlib").exists())
            self.assertFalse((snapshot / "debug/incremental").exists())
            dependency = snapshot / "debug/deps/libdependency-123.rlib"
            self.assertTrue(dependency.is_file())
            self.assertEqual(dependency.stat().st_ino, (profile / "deps/libdependency-123.rlib").stat().st_ino)
            _, cleanup = named(self.steps, "Remove the temporary clippy target snapshot")
            subprocess.run(["bash", "-c", cleanup["run"]], check=True, capture_output=True, text=True,
                           env={**os.environ, "RUNNER_TEMP": str(repo / "temp"), "SNAPSHOT_PATH": str(snapshot)})
            self.assertFalse(snapshot.exists())
            self.assertTrue((profile / "deps/libdependency-123.rlib").is_file())
            self.assertTrue((profile / "deps/libworkspace-123.rlib").is_file())

    def test_unlinked_target_is_stripped_in_place(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            repo = pathlib.Path(folder)
            tree, profile, outputs = self.run_strip(repo, linked=False)
            self.assertEqual(outputs["target-path"], "cmux-tui/target")
            self.assertNotIn("snapshot-path", outputs)
            self.assertFalse((profile / "deps/libworkspace-123.rlib").exists())
            self.assertTrue((profile / "deps/libdependency-123.rlib").is_file())


class BaseRunOnAWarmPoolSlotTest(unittest.TestCase):
    """A base run whose pool warm target is recorded (pool-warm hit) still keys the build and saves it.

    Base runs on cmux-runner-pool-* usually find the slot's tree, and the CARGO_HOME and key steps skipped a hit, so
    the save (gated on the key) never ran there and R2 still never got the key pull requests read.
    """

    def setUp(self) -> None:
        self.steps = clippy_steps()

    def test_hit_run_moves_to_the_seed_home_and_keys_the_build(self) -> None:
        _, home = named(self.steps, "Build under the clippy seed's CARGO_HOME")
        _, key = step_id(self.steps, "r2-cargo-key")
        for item in (home, key):
            self.assertNotIn("pool-warm.outputs.hit", item["if"], item.get("name"))
        _, strip = step_id(self.steps, "r2-cargo-strip")
        self.assertNotIn("pool-warm.outputs.hit", strip["if"])

    def test_hit_run_never_downloads_the_build(self) -> None:
        _, target = step_id(self.steps, "r2-cargo-target")
        self.assertIn("steps.pool-warm.outputs.hit != 'true'", target["if"])

    def test_a_key_r2_holds_is_not_saved_again(self) -> None:
        held_index, held = step_id(self.steps, "r2-cargo-held")
        strip_index, strip = step_id(self.steps, "r2-cargo-strip")
        self.assertLess(held_index, strip_index)
        self.assertIn("steps.r2-cargo-held.outputs.held != 'true'", strip["if"])
        self.assertIn("github.ref == 'refs/heads/feat-cmux-next'", held["if"])
        self.assertNotIn("pull_request", held["if"])
        self.assertTrue(held.get("continue-on-error"))

    def probe(self, stored: set[str]) -> tuple[dict[str, str], list[str]]:
        import http.server
        import threading

        methods: list[str] = []

        class Handler(http.server.BaseHTTPRequestHandler):
            def answer(self) -> None:
                methods.append(self.command)
                found = self.path in stored
                self.send_response(200 if found else 404)
                self.send_header("Content-Length", "3" if found else "0")
                self.end_headers()
                if found and self.command == "GET":
                    self.wfile.write(b"zst")

            do_HEAD = answer
            do_GET = answer

            def log_message(self, *args: object) -> None:
                pass

        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        _, held = step_id(self.steps, "r2-cargo-held")
        try:
            with tempfile.TemporaryDirectory() as folder:
                output = pathlib.Path(folder) / "output"
                output.write_text("")
                env = {k: v for k, v in os.environ.items() if k != "CI_CACHE_R2_NAMESPACE"}
                env.update({**held.get("env", {}), "CI_CACHE_R2_PUBLIC_URL": f"http://127.0.0.1:{server.server_port}",
                            "KEY": "cmux-tui-spec-clippy-cargo-v2-641812fe-0123456789abcdef", "RUNNER_OS": "Linux",
                            "RUNNER_ARCH": "X64", "GITHUB_OUTPUT": str(output)})
                subprocess.run(["bash", "-c", held["run"]], check=True, capture_output=True, text=True, env=env)
                outputs = dict(line.split("=", 1) for line in output.read_text().splitlines())
        finally:
            server.shutdown()
        return outputs, methods

    def test_probe_finds_a_held_key_without_downloading_it(self) -> None:
        stored = {"/v1/Linux-X64/objects/cmux-tui-spec-clippy-cargo-v2-641812fe-0123456789abcdef.tar.zst"}
        outputs, methods = self.probe(stored)
        self.assertEqual(outputs.get("held"), "true")
        self.assertEqual(set(methods), {"HEAD"})

    def test_probe_misses_a_key_r2_lacks(self) -> None:
        outputs, methods = self.probe(set())
        self.assertNotIn("held", outputs)
        self.assertEqual(set(methods), {"HEAD"})


if __name__ == "__main__":
    unittest.main()
