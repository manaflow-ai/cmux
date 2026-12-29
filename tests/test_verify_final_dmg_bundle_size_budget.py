#!/usr/bin/env python3
"""Tests for cmux/scripts/ci/nightly-steps/verify-final-dmg-bundle-size-budget.sh."""
from __future__ import annotations

import os
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/nightly-steps/verify-final-dmg-bundle-size-budget.sh"


def _write_exec(path: Path, content: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


class VerifyFinalDmgBundleSizeBudgetTest(unittest.TestCase):
    def test_prev_dmg_attach_uses_noverify_and_noautoopen(self) -> None:
        text = SCRIPT.read_text(encoding="utf-8")
        self.assertIn(
            'hdiutil attach -nobrowse -readonly -noverify -noautoopen -mountpoint "$prev_mnt" "$prev_dmg"',
            text,
        )

    def _run_harness(self, *, check_rc: int = 0, curl_fail: bool = False, require_overlap: bool = False):
        with tempfile.TemporaryDirectory() as tmp:
            td = Path(tmp)
            repo = td / "repo"
            scripts_dir = repo / "scripts/ci/nightly-steps"
            scripts_dir.mkdir(parents=True)
            barrier_dir = td / "barrier"
            barrier_dir.mkdir()
            # Copy the real script under test into the fixture tree so relative paths resolve cleanly.
            target_script = scripts_dir / "verify-final-dmg-bundle-size-budget.sh"
            target_script.write_text(SCRIPT.read_text(encoding="utf-8"), encoding="utf-8")
            target_script.chmod(0o755)

            _write_exec(repo / "tests/test_strip_release_bundle_atom_info.sh", "#!/usr/bin/env bash\nexit 0\n")
            _write_exec(
                scripts_dir / "final-dmg-mount.sh",
                f"#!/usr/bin/env bash\necho '{repo}/mounted/cmux.app'\n",
            )
            (repo / "mounted/cmux.app").mkdir(parents=True)
            (repo / "final-dmg").mkdir(parents=True)
            (repo / "final-dmg/cmux-nightly-next-macos-arm64.dmg").write_bytes(b"dmg")
            (repo / "scripts/cmux-next").mkdir(parents=True)
            (repo / "scripts/cmux-next/bundle-size-budget.json").write_text("{}", encoding="utf-8")

            # Stub publish-nightly-next-r2.py previous-nightly-dmg
            _write_exec(
                repo / "scripts/ci/publish-nightly-next-r2.py",
                "#!/usr/bin/env python3\nprint('https://example.test/prev.dmg 123456')\n",
            )

            # Stub bundle-size.py with a deterministic 5-way rendezvous barrier when require_overlap=True.
            overlap_cmds = ("summary", "breakdown", "report", "check", "curl")
            _write_exec(
                repo / "scripts/cmux-next/bundle-size.py",
                f"""#!/usr/bin/env python3
import json, sys, time
from pathlib import Path
cmd = sys.argv[1]
if {require_overlap!r} and cmd in ("summary", "breakdown", "report", "check"):
    b = Path({str(barrier_dir)!r})
    (b / cmd).write_text("ready")
    want = {list(overlap_cmds)!r}
    deadline = time.monotonic() + 10.0
    while not all((b / n).exists() for n in want):
        if time.monotonic() >= deadline:
            sys.exit(f"overlap barrier timeout in {{cmd}}: {{[p.name for p in b.iterdir()]}}")
        time.sleep(0.02)
if cmd == "summary":
    idx = sys.argv.index("--json")
    Path(sys.argv[idx + 1]).write_text(json.dumps({{"over_budget": False}}))
    print("**200 MB** (+1 MB)")
elif cmd == "breakdown":
    idx = sys.argv.index("--json")
    Path(sys.argv[idx + 1]).write_text(json.dumps({{
        "schema": 1, "version": 1, "app_bytes": 10, "dmg_bytes": 5,
        "symbols_bytes": 1, "debug_files_bytes": 0, "unwind_bytes": 0,
        "duplicate_extra_bytes": 0, "categories": [{{"key": "core", "bytes": 10}}]
    }}))
    print("| core | 10 B |")
elif cmd == "files":
    idx = sys.argv.index("--json")
    Path(sys.argv[idx + 1]).write_text("{{}}")
elif cmd == "diff":
    if "--annotation" in sys.argv:
        print("+1 MB core")
    else:
        print("| file | +1 MB |")
elif cmd == "report":
    print("REPORT OK")
elif cmd == "check":
    print("CHECK OUTPUT")
    sys.exit({check_rc})
""",
            )

            fake_bin = td / "bin"
            hdiutil_log = td / "hdiutil.log"
            _write_exec(
                fake_bin / "hdiutil",
                f"""#!/usr/bin/env bash
echo "$@" >> "{hdiutil_log}"
if [ "$1" = "attach" ]; then
  prev=""
  for a in "$@"; do
    if [ "$prev" = "-mountpoint" ]; then
      mkdir -p "$a/cmux.app"
    fi
    prev="$a"
  done
fi
exit 0
""",
            )
            curl_exit = 22 if curl_fail else 0
            curl_barrier = ""
            if require_overlap:
                curl_barrier = f"""
: > "{barrier_dir}/curl"
i=0
while [ ! -f "{barrier_dir}/summary" ] || [ ! -f "{barrier_dir}/breakdown" ] || [ ! -f "{barrier_dir}/report" ] || [ ! -f "{barrier_dir}/check" ]; do
  i=$((i + 1))
  [ "$i" -lt 200 ] || {{ echo "curl overlap barrier timeout" >&2; exit 99; }}
  sleep 0.05
done
"""
            _write_exec(
                fake_bin / "curl",
                f"""#!/usr/bin/env bash
{curl_barrier}
if [ {curl_exit} -ne 0 ]; then exit {curl_exit}; fi
prev=""
for a in "$@"; do
  if [ "$prev" = "-o" ]; then
    printf 'prev' > "$a"
  fi
  prev="$a"
done
exit 0
""",
            )

            runner_temp = td / "runner-temp"
            runner_temp.mkdir()
            summary = td / "summary.md"
            summary.write_text("", encoding="utf-8")

            env = os.environ.copy()
            env.update(
                {
                    "PATH": f"{fake_bin}:{env['PATH']}",
                    "RUNNER_TEMP": str(runner_temp),
                    "GITHUB_STEP_SUMMARY": str(summary),
                    "CHANNEL_DMG_PREFIX": "cmux-nightly-next-macos",
                    "NIGHTLY_VARIANT": "arm64",
                    "BUDGET_VARIANT": "arm64",
                    "NIGHTLY_BUILD": "999",
                    "BUNDLE_SIZE_PUBLISHED_FEED": str(td / "appcast.xml"),
                }
            )
            proc = subprocess.run(
                ["bash", str(target_script)],
                cwd=repo,
                env=env,
                capture_output=True,
                text=True,
                timeout=30,
            )
            return (
                proc,
                summary.read_text(encoding="utf-8"),
                hdiutil_log.read_text(encoding="utf-8") if hdiutil_log.exists() else "",
            )

    def test_parallel_overlap_and_deterministic_summary(self) -> None:
        # 5-way rendezvous barrier proves summary, breakdown, report, check, and prev-DMG curl run concurrently.
        proc, summary, hdiutil_log = self._run_harness(check_rc=0, curl_fail=False, require_overlap=True)
        self.assertEqual(proc.returncode, 0, proc.stderr + proc.stdout)
        self.assertIn("::notice title=Bundle size::200 MB (+1 MB)", proc.stdout)
        self.assertIn("::notice title=Bundle size breakdown::", proc.stdout)
        self.assertIn("::notice title=Bundle size growers::+1 MB core", proc.stdout)
        self.assertIn("CHECK OUTPUT", proc.stdout)
        self.assertIn("### Bundle size", summary)
        self.assertIn("#### Growers and shrinkers since the previous nightly", summary)
        self.assertIn("REPORT OK", summary)
        self.assertIn("-noverify -noautoopen", hdiutil_log)

    def test_check_failure_still_writes_summary_and_propagates_exit_code(self) -> None:
        proc, summary, _ = self._run_harness(check_rc=3, curl_fail=True, require_overlap=False)
        self.assertEqual(proc.returncode, 3)
        self.assertIn("CHECK OUTPUT", proc.stdout)
        self.assertIn("### Bundle size", summary)
        self.assertIn("REPORT OK", summary)
        self.assertNotIn("Growers and shrinkers", summary)


if __name__ == "__main__":
    unittest.main()
