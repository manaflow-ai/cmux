#!/usr/bin/env python3
"""The nightly-next tick and the nightly's bundle step agree on which cmux-tui tree fits an app.

Leo, 2026-11-25: "Just keep the train going like 24/7, constantly. And, making sure that like these
asynchronous things, like they don't randomly wait each other forever and deadlock".

Run 46250330635 (2026-11-29): the tick promoted a commit on an older tree (older-tree-for-tip.sh: same
daemon-capabilities.json), the bundle step refused that tree at check-daemon-capabilities.sh --static-only
(the app failed check-app-capability-references.py, which no tree changes), and then waited the whole
1800 s budget for the build commit's own tree, which fails the same check. Two rules judged one tree.

Now one check answers both (scripts/ci/nightly_fallback_covers.py, its needed set from
scripts/cmux-next/daemon_capability_needs.py, which check-daemon-capabilities.sh --static-only reads too):
- AgreeOnCapabilityChange replays a daemon-capabilities change in a scratch git repo and asks the tick's
  side (nightly_fallback_covers.py, what older-tree-for-tip.sh runs) and the bundle's side (the real
  check-daemon-capabilities.sh --static-only on a manifest of the client's static capabilities).
- RefusedFallbackSkips runs the bundle step with stubs: an app that fails the references check fails at
  once, a refused fallback takes the next installable tree (older-tree-for-tip.sh), else the build
  commit's tree within a 240 s bound, not the 1800 s budget.

Run: python3 tests/test_nightly_fallback_predicate_agree.py (git only, no network).
"""
from __future__ import annotations

import importlib.util
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
_git_fixture_spec = importlib.util.spec_from_file_location("git_fixture_env", ROOT / "tests" / "git_fixture_env.py")
git_fixture_env = importlib.util.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)
COVERS = ROOT / "scripts/ci/nightly_fallback_covers.py"
CHECK = ROOT / "scripts/cmux-next/check-daemon-capabilities.sh"
NEEDS = ROOT / "scripts/cmux-next/daemon_capability_needs.py"
REFERENCES = ROOT / "scripts/cmux-next/check-app-capability-references.py"
STEP = ROOT / "scripts/ci/nightly-steps/app-bundle-cmux-tui-client.sh"

WORKSPACE = '[workspace]\nmembers = ["crates/cmux-tui-core"]\n'
CORE_MANIFEST = '[package]\nname = "cmux-tui-core"\n\n[dependencies]\nserde = "1"\n'
LIST = 'pub const LIST: &[&str] = &["identify-v1", "history-v1"];\n'


def load(path: Path, name: str):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


def git(repo: Path, *args: str) -> str:
    env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
           "GIT_COMMITTER_EMAIL": "t@t", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"}
    return subprocess.run(["git", "-C", str(repo), *args], capture_output=True, text=True, check=True,
                          env=env).stdout.strip()


def write(root: Path, rel: str, text: str, mode: int | None = None) -> Path:
    path = root / rel
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")
    if mode is not None:
        path.chmod(mode)
    return path


def capabilities_json(optional: list[str]) -> str:
    return json.dumps({"comment": "", "required": ["identify-v1"], "optional": optional,
                       "unservedByBundledDaemon": []}) + "\n"


# A stand-in for scripts/ci/app_client_contract.py: `serves` exits STUB_CONTRACT_RC (1: the client lacks a subcommand
# this app spawns), `digest` prints one, and each call is recorded in CONTRACT_RECORD.
CONTRACT_STUB = r"""import os, sys
open(os.environ.get("CONTRACT_RECORD") or os.devnull, "a").write("contract " + " ".join(sys.argv[1:]) + "\n")
if sys.argv[1] == "digest":
    print("d" * 64)
sys.exit(int(os.environ.get("STUB_CONTRACT_RC") or 0) if sys.argv[1] == "serves" else 0)
"""


class AgreeOnCapabilityChange(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory(prefix="fallback-agree.")
        self.addCleanup(self.tmp.cleanup)
        base = Path(self.tmp.name)
        self.repo = base / "repo"
        self.repo.mkdir()
        git(self.repo, "init", "-q", "-b", "main")
        write(self.repo, "cmux-tui/Cargo.toml", WORKSPACE)
        write(self.repo, "cmux-tui/crates/cmux-tui-core/Cargo.toml", CORE_MANIFEST)
        write(self.repo, "cmux-tui/crates/cmux-tui-core/src/server/capabilities.rs", LIST)
        write(self.repo, "plans/cmux-next/daemon-capabilities.json", capabilities_json(["history-v1"]))
        git(self.repo, "add", "-A")
        git(self.repo, "commit", "-qm", "old client")
        self.old = git(self.repo, "rev-parse", "HEAD")
        # The bundle's check as it runs on the signing Mac, in a checkout with no app sources (so it skips
        # check-app-capability-references.py, which RefusedFallbackSkips covers).
        self.bundle = base / "bundle"
        shutil.copy(CHECK, write(self.bundle, "scripts/cmux-next/check-daemon-capabilities.sh", ""))
        shutil.copy(NEEDS, self.bundle / "scripts/cmux-next/daemon_capability_needs.py")
        (self.bundle / "scripts/cmux-next/check-daemon-capabilities.sh").chmod(0o755)
        self.binary = write(self.bundle, "app/bin/cmux-tui", "#!/bin/sh\nexit 0\n", 0o755)
        self.covers = load(COVERS, "nightly_fallback_covers_agree")
        self.needs = load(NEEDS, "daemon_capability_needs_agree")

    def commit(self, message: str, files: dict[str, str]) -> str:
        for rel, text in files.items():
            write(self.repo, rel, text)
        git(self.repo, "add", "-A")
        git(self.repo, "commit", "-qm", message)
        return git(self.repo, "rev-parse", "HEAD")

    def tick_accepts(self, app: str, client: str) -> bool:
        result = subprocess.run([sys.executable, "-I", str(COVERS), "--repo", str(self.repo), "--app-commit", app,
                                 "--client-commit", client], capture_output=True, text=True, timeout=120)
        self.assertIn(result.returncode, (0, 1), result.stderr)
        return result.returncode == 0

    def bundle_accepts(self, app: str, client: str) -> bool:
        # The installed binary's manifest (`cmux-tui __daemon-capabilities --json`): the capabilities its
        # source defines, less the ones identify adds only at runtime.
        defined = self.covers.daemon_capabilities(self.repo, client, self.covers.checker())
        static = sorted(defined - self.needs.RUNTIME_ONLY)
        write(self.bundle, "app/bin/daemon-capabilities.json", json.dumps({"cmuxTui": static}))
        app_list = write(self.bundle, "app-capabilities.json",
                         git(self.repo, "show", f"{app}:plans/cmux-next/daemon-capabilities.json") + "\n")
        result = subprocess.run(["bash", str(self.bundle / "scripts/cmux-next/check-daemon-capabilities.sh"),
                                 "--static-only", "--binary", str(self.binary), "--capabilities", str(app_list)],
                                capture_output=True, text=True, timeout=60)
        if result.returncode != 0:
            self.assertIn("static capability manifest is missing", result.stderr)
        return result.returncode == 0

    def test_a_new_capability_the_old_tree_lacks_is_refused_by_both(self) -> None:
        # #45928's shape: the daemon constant and the app's list in one commit.
        tip = self.commit("language packs", {
            "cmux-tui/crates/cmux-tui-core/src/language_packs.rs":
                'pub(crate) const CAPABILITY: &str = "language-packs-v1";\n',
            "plans/cmux-next/daemon-capabilities.json": capabilities_json(["history-v1", "language-packs-v1"]),
        })
        self.assertFalse(self.tick_accepts(tip, self.old))
        self.assertFalse(self.bundle_accepts(tip, self.old))
        # The tip's own tree fits on both sides.
        self.assertTrue(self.tick_accepts(tip, tip))
        self.assertTrue(self.bundle_accepts(tip, tip))

    def test_no_capability_change_is_accepted_by_both(self) -> None:
        tip = self.commit("unrelated", {"README.md": "unrelated\n"})
        self.assertTrue(self.tick_accepts(tip, self.old))
        self.assertTrue(self.bundle_accepts(tip, self.old))

    def test_a_new_runtime_only_capability_is_accepted_by_both(self) -> None:
        # identify adds it at daemon startup: the static manifest never lists it, so the bundle never asked
        # for it, and the tick (which did, from git) refused a tree the bundle takes.
        runtime = "agent-session-start-v1"
        self.assertIn(runtime, self.needs.RUNTIME_ONLY)
        tip = self.commit("runtime capability", {
            "cmux-tui/crates/cmux-tui-core/src/agent_start.rs": f'pub const START_CAPABILITY: &str = "{runtime}";\n',
            "plans/cmux-next/daemon-capabilities.json": capabilities_json(["history-v1", runtime]),
        })
        self.assertTrue(self.bundle_accepts(tip, self.old))
        self.assertTrue(self.tick_accepts(tip, self.old))

    def test_an_app_failing_the_references_check_fits_no_tree(self) -> None:
        # check-daemon-capabilities.sh runs check-app-capability-references.py on the checkout before the
        # manifest: an app it refuses fails with every tree. The shared check says so (exit 3).
        app = Path(self.tmp.name) / "app-checkout"
        (app / "Packages/macOS/CmuxNext/Sources").mkdir(parents=True)
        (app / "cmux-tui/crates/cmux-tui-core").mkdir(parents=True)
        refs = subprocess.run([sys.executable, "-I", str(REFERENCES), "--repo", str(app)],
                              capture_output=True, text=True, timeout=120)
        self.assertNotEqual(refs.returncode, 0, refs.stdout)
        result = subprocess.run([sys.executable, "-I", str(COVERS), "--repo", str(self.repo), "--app-commit",
                                 self.old, "--client-commit", self.old, "--app-references", str(app)],
                                capture_output=True, text=True, timeout=120)
        self.assertEqual(result.returncode, 3, result.stderr)
        self.assertIn("check-app-capability-references.py", result.stderr)
        # A checkout without the app's sources skips it, as check-daemon-capabilities.sh does.
        result = subprocess.run([sys.executable, "-I", str(COVERS), "--repo", str(self.repo), "--app-commit",
                                 self.old, "--client-commit", self.old, "--app-references", str(self.repo)],
                                capture_output=True, text=True, timeout=120)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_the_bundle_check_reads_the_shared_needed_set(self) -> None:
        text = CHECK.read_text(encoding="utf-8")
        self.assertIn("daemon_capability_needs.py\" manifest", text)
        self.assertNotIn("runtime_only = {", text)
        self.assertIn("needs().needed(app)", COVERS.read_text(encoding="utf-8"))
        self.assertIn("nightly_fallback_covers.py", (ROOT / "scripts/cmux-next/older-tree-for-tip.sh").read_text())


TIP_KEY, TIP_COMMIT = "a" * 40, "b" * 40
BAD_KEY, BAD_COMMIT = "c" * 40, "d" * 40
NEXT_KEY, NEXT_COMMIT = "e" * 40, "f" * 40


class RefusedFallbackSkips(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="nightly-refused-fallback."))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        repo = self.tmp / "repo"
        shutil.copy(STEP, write(repo, f"scripts/ci/nightly-steps/{STEP.name}", ""))
        shutil.copy(ROOT / "scripts/ci/timeout.sh", repo / "scripts/ci/timeout.sh")
        self.record = self.tmp / "record"
        stubs = {
            "scripts/install-cmux-tui-client.sh":
                '#!/usr/bin/env bash\nprev=""\nfor a; do [ "$prev" = --expected-commit ] && echo "$a" > "$INSTALLED"; '
                'prev="$a"; done\necho "install $(cat "$INSTALLED")" >> "$RECORD"\n',
            "scripts/strip-release-bundle.sh": "#!/bin/sh\n",
            "scripts/cmux-next/write-cmux-tui-version.sh": "#!/bin/sh\n",
            # The contract check passes here: this file is about the capability predicate.
            "scripts/ci/app_client_contract.py": CONTRACT_STUB,
            # The bundle's static check: refuses the BAD tree's client.
            "scripts/cmux-next/check-daemon-capabilities.sh":
                '#!/usr/bin/env bash\n[ "$(cat "$INSTALLED")" != "$BAD_COMMIT" ] || '
                '{ echo "the bundled static capability manifest is missing x-v1" >&2; exit 1; }\n',
            "scripts/cmux-next/check-app-capability-references.py": "print('references: x-v1 is not defined')\n",
            # The build commit's tree: published at the AWAIT_PUBLISHES_ON-th wait, else never.
            "scripts/cmux-next/await-tree-client.sh":
                '#!/usr/bin/env bash\nn=$(( $(cat "$COUNT" 2>/dev/null || echo 0) + 1 )); echo $n > "$COUNT"\n'
                'echo "await wait=$CMUX_TUI_TREE_CLIENT_WAIT_SECONDS" >> "$RECORD"\n'
                '[ "${AWAIT_PUBLISHES_ON:-0}" = "$n" ] && { echo "$TIP_COMMIT"; exit 0; }\nexit 1\n',
            # The tick's answer for the next installable tree.
            "scripts/cmux-next/older-tree-for-tip.sh":
                '#!/usr/bin/env bash\necho "older rejected=[$CMUX_TUI_TREE_REJECTED_KEYS]" >> "$RECORD"\n'
                '[ -n "${NEXT_OUT:-}" ] || exit 1\nprintf "%b" "$NEXT_OUT"\n',
            # The shared check: APP_RC for the app alone (client == app), COVERS_RC for a tree.
            "scripts/ci/nightly_fallback_covers.py":
                'import os, sys\na = sys.argv\napp, client = a[a.index("--app-commit") + 1], a[a.index("--client-commit") + 1]\n'
                'open(os.environ["RECORD"], "a").write(f"covers {app} {client}\\n")\n'
                'sys.exit(int(os.environ.get("APP_RC" if app == client else "COVERS_RC", "0")))\n',
            "scripts/cmux-next/pin-cmux-tui.sh":
                '#!/usr/bin/env bash\n[ "$1" = resolve-newest-published ] || exit 0\n'
                '[ -n "${SEARCH_OUT:-}" ] || exit 1\nprintf "%b" "$SEARCH_OUT"\n',
        }
        for rel, body in stubs.items():
            write(repo, rel, body, 0o755)
        self.repo = repo
        (self.tmp / "runner").mkdir()
        self.env = git_fixture_env.fixture_env({
            "PATH": os.environ["PATH"], "HOME": str(self.tmp), "RECORD": str(self.record),
            "INSTALLED": str(self.tmp / "installed"), "COUNT": str(self.tmp / "count"),
            "BAD_COMMIT": BAD_COMMIT, "TIP_COMMIT": TIP_COMMIT,
            "RUNNER_TEMP": str(self.tmp / "runner"), "GITHUB_OUTPUT": str(self.tmp / "out"),
            "GITHUB_STEP_SUMMARY": str(self.tmp / "summary"), "NIGHTLY_COMPILE_ARCHS": "arm64",
            "CMUX_TUI_CLIENT_COMMIT": TIP_COMMIT, "CMUX_TUI_CLIENT_KEY": TIP_KEY,
            "CMUX_TUI_CLIENT_CACHE": str(self.tmp / "cache"), "TREE_PENDING": "true",
            "TREE_CANDIDATES": TIP_COMMIT, "TREE_FALLBACK": f"{BAD_COMMIT} {BAD_KEY}",
            # These cases test the fallback chain under the in-run tree (RFD 0021), which builds the tip's
            # client set when its tree is not published; off here, as when that build fails.
            "CMUX_TUI_TREE_IN_RUN": "off",
        })
        self.next_out = f"commit={NEXT_COMMIT}\\nkey={NEXT_KEY}\\nsource_commit={TIP_COMMIT}\\ntree_from={'1' * 40} 9 1\\n"

    def run_step(self, **env: str) -> tuple[subprocess.CompletedProcess[str], list[str], str]:
        result = subprocess.run(["bash", f"scripts/ci/nightly-steps/{STEP.name}"], cwd=self.repo,
                                env=dict(self.env, **env), capture_output=True, text=True, timeout=60)
        record = self.record.read_text().splitlines() if self.record.exists() else []
        out = (self.tmp / "out").read_text() if (self.tmp / "out").exists() else ""
        return result, record, out

    def test_an_app_failing_the_references_check_fails_at_once(self) -> None:
        result, record, out = self.run_step(APP_RC="3", NEXT_OUT=self.next_out)
        log = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, log)
        self.assertIn("no cmux-tui tree passes the bundle's check", log)
        # One wait, the bounded first look for the build commit's tree; none after the refusal.
        self.assertEqual([line for line in record if line.startswith("await")], ["await wait=240"], record)
        self.assertFalse(any(line.startswith("older") for line in record), record)
        self.assertEqual(out, "")

    def test_a_refused_fallback_takes_the_next_installable_tree(self) -> None:
        result, record, out = self.run_step(NEXT_OUT=self.next_out)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(f"key={NEXT_KEY}", out)
        self.assertIn("tree=fallback", out)
        self.assertIn(f"older rejected=[ {BAD_KEY}]", record)
        self.assertEqual([line for line in record if line.startswith("await")], ["await wait=240"], record)

    def test_no_other_tree_waits_the_bound_not_the_budget(self) -> None:
        result, record, out = self.run_step(AWAIT_PUBLISHES_ON="2")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("tree=exact", out)
        self.assertIn(f"commit={TIP_COMMIT}", out)
        self.assertEqual([line for line in record if line.startswith("await")], ["await wait=240", "await wait=240"])

    def test_no_other_tree_and_no_build_commit_tree_fails_after_the_bound(self) -> None:
        result, record, out = self.run_step(CMUX_TUI_TREE_REJECTED_FALLBACK_WAIT_SECONDS="60")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no installable cmux-tui tree", result.stdout + result.stderr)
        self.assertEqual([line for line in record if line.startswith("await")], ["await wait=240", "await wait=60"])

    def test_a_searched_tree_the_shared_check_refuses_is_skipped_before_install(self) -> None:
        searched = f"commit={BAD_COMMIT}\\nkey={BAD_KEY}\\nsource_commit={'2' * 40}\\n"
        result, record, out = self.run_step(TREE_FALLBACK="", SEARCH_OUT=searched, COVERS_RC="1", NEXT_OUT=self.next_out)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(f"key={NEXT_KEY}", out)
        self.assertNotIn(f"install {BAD_COMMIT}", record)
        self.assertIn(f"covers HEAD {'2' * 40}", record)


if __name__ == "__main__":
    unittest.main()
