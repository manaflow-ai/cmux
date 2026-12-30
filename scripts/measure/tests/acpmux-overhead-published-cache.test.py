#!/usr/bin/env python3
"""Tests for published-first acpmux resolution, lazy ghostty submodule init,
and harness-scoped cached npm installs in scripts/measure/acpmux-overhead.sh.
"""
from __future__ import annotations

import hashlib
import json
import os
import shutil
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
SCRIPT = ROOT / "scripts/measure/acpmux-overhead.sh"
REMOVE_SCRATCH = ROOT / "scripts/measure/remove-scratch.sh"


def make_exec(path: Path, content: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


class AcpmuxOverheadPublishedCacheTests(unittest.TestCase):
    def _setup_repo(self, td: Path, *, publish_acpmux: bool = True) -> dict[str, Path]:
        repo = td / "repo"
        bindir = td / "bin"
        tools_cache = td / "tools-cache"
        calls_dir = td / "calls"
        for d in (repo, bindir, tools_cache, calls_dir):
            d.mkdir(parents=True, exist_ok=True)

        (repo / "scripts/measure").mkdir(parents=True, exist_ok=True)
        (repo / "scripts/cmux-next").mkdir(parents=True, exist_ok=True)
        (repo / "scripts/ci").mkdir(parents=True, exist_ok=True)
        (repo / "cmux-tui").mkdir(parents=True, exist_ok=True)
        (repo / "ghostty-next").mkdir(parents=True, exist_ok=True)

        shutil.copy2(SCRIPT, repo / "scripts/measure/acpmux-overhead.sh")
        shutil.copy2(REMOVE_SCRATCH, repo / "scripts/measure/remove-scratch.sh")
        (repo / "scripts/measure/pinned-node.sh").write_text(
            "measure_ensure_npm() { return 0; }\n", encoding="utf-8"
        )
        (repo / "scripts/measure/acpmux-overhead-budgets.json").write_text(
            json.dumps({"claude": {}}), encoding="utf-8"
        )
        (repo / "scripts/ci/cmux_tui_tree_key.py").write_text(
            'print("deadbeef1234")\n', encoding="utf-8"
        )
        (repo / "cmux-tui/Cargo.toml").write_text("[workspace]\n", encoding="utf-8")

        published_cmux = td / "published-cmux"
        published_cmux.write_bytes(b"#!/bin/sh\necho cmux\n")
        cmux_sha = hashlib.sha256(published_cmux.read_bytes()).hexdigest()

        published_acpmux = td / "published-acpmux"
        make_exec(published_acpmux, "#!/bin/sh\necho published-acpmux\n")

        # Stub pin-cmux-tui.sh
        make_exec(
            repo / "scripts/cmux-next/pin-cmux-tui.sh",
            f"""#!/usr/bin/env bash
printf '%s\\n' "$*" >> "{calls_dir}/pin.calls"
case "$1" in
  fetch-acpmux)
    if [[ "{1 if publish_acpmux else 0}" == "1" ]]; then
      exit 0
    fi
    exit 1
    ;;
  acpmux-path)
    echo "{published_acpmux}"
    exit 0
    ;;
esac
exit 1
""",
        )

        # Stub build-acpmux.sh
        make_exec(
            repo / "scripts/cmux-next/build-acpmux.sh",
            f"""#!/usr/bin/env bash
printf '%s\\n' "$*" >> "{calls_dir}/build-acpmux.calls"
if [[ "$*" == *"--cached-only"* ]]; then
  exit 1
fi
out=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --output) out="$2"; shift 2 ;;
    *) shift ;;
  esac
done
printf '#!/bin/sh\\necho built-acpmux\\n' > "$out"
chmod +x "$out"
exit 0
""",
        )

        # Stub acpmux-overhead-bench.py
        make_exec(
            repo / "scripts/cmux-next/acpmux-overhead-bench.py",
            """#!/usr/bin/env python3
import argparse, json
p = argparse.ArgumentParser()
p.add_argument("--acpmux")
p.add_argument("--harness")
p.add_argument("-n", type=int)
p.add_argument("--mode")
p.add_argument("--tool-calls", type=int)
p.add_argument("--label")
p.add_argument("--json")
p.add_argument("--md")
args, _ = p.parse_known_args()
metrics = ("ready", "first", "end", "warm_first", "warm_end", "tool_rt", "tool_end", "requests", "request_kb_each")
sample = {m: 1.0 for m in metrics}
sample["tool_nice"] = 0
sample["tool_pri"] = 31
sample["tool_calls"] = 5
row = {
    "errors": 0,
    "delta_p50": {m: 0.0 for m in metrics},
    "runs": {"raw": [sample], "acpmux": [sample]},
}
with open(args.json, "w") as f:
    json.dump({h: row for h in args.harness.split(",")}, f)
with open(args.md, "w") as f:
    f.write("| stub |\\n")
print("| stub |")
""",
        )

        # Stub OS/CLI tools on PATH
        for tool in ("scutil", "sw_vers"):
            make_exec(bindir / tool, "#!/bin/sh\necho stub\n")
        make_exec(
            bindir / "sysctl",
            '#!/bin/sh\ncase "$2" in hw.ncpu) echo 8 ;; *) echo "0.1 0.1 0.1" ;; esac\n',
        )
        make_exec(
            bindir / "curl",
            f"""#!/usr/bin/env bash
out=""
url=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    http*|https*) url="$1"; shift ;;
    *) shift ;;
  esac
done
if [[ "$url" == *.sha256 ]]; then
  echo "{cmux_sha}  cmux-tui"
elif [[ -n "$out" ]]; then
  cp "{published_cmux}" "$out"
fi
exit 0
""",
        )
        make_exec(bindir / "node", "#!/bin/sh\necho v22.18.0\n")
        make_exec(
            bindir / "npm",
            f"""#!/usr/bin/env bash
printf '%s\\n' "$*" >> "{calls_dir}/npm.calls"
prefix=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --prefix) prefix="$2"; shift 2 ;;
    *) shift ;;
  esac
done
mkdir -p "$prefix/node_modules/.bin"
for h in claude codex opencode gemini pi; do
  printf '#!/bin/sh\\necho 1.0.0\\n' > "$prefix/node_modules/.bin/$h"
  chmod +x "$prefix/node_modules/.bin/$h"
done
exit 0
""",
        )
        # Wrap git to record submodule update calls while delegating to real git
        real_git = shutil.which("git")
        make_exec(
            bindir / "git",
            f"""#!/usr/bin/env bash
if [[ "$1" == "submodule" ]]; then
  printf '%s\\n' "$*" >> "{calls_dir}/submodule.calls"
  exit 0
fi
exec "{real_git}" "$@"
""",
        )
        # Provide shasum on Linux if missing (use sha256sum)
        if not shutil.which("shasum"):
            make_exec(
                bindir / "shasum",
                '#!/usr/bin/env bash\nshift 2\nexec sha256sum "$@"\n',
            )

        # Initialize git repo
        subprocess.run([real_git, "init", "-q"], cwd=repo, check=True)
        subprocess.run([real_git, "config", "user.email", "test@example.com"], cwd=repo, check=True)
        subprocess.run([real_git, "config", "user.name", "Test"], cwd=repo, check=True)
        subprocess.run([real_git, "add", "."], cwd=repo, check=True)
        subprocess.run([real_git, "commit", "-q", "-m", "init"], cwd=repo, check=True)

        return {"repo": repo, "bindir": bindir, "tools_cache": tools_cache, "calls": calls_dir}

    def _run(self, ctx: dict[str, Path], *args: str) -> subprocess.CompletedProcess:
        env = dict(os.environ)
        env["PATH"] = f"{ctx['bindir']}:{env['PATH']}"
        env["CMUX_ACPMUX_TOOLS_CACHE"] = str(ctx["tools_cache"])
        return subprocess.run(
            ["bash", "scripts/measure/acpmux-overhead.sh", *args],
            cwd=ctx["repo"],
            env=env,
            capture_output=True,
            text=True,
            timeout=30,
            check=False,
        )

    def test_published_acpmux_skips_cargo_and_submodule_and_caches_scoped_npm(self) -> None:
        with tempfile.TemporaryDirectory(prefix="acpmux-ov-pub-") as td:
            ctx = self._setup_repo(Path(td), publish_acpmux=True)

            # First run: published acpmux hit, scoped npm install (claude only), populates cache
            r1 = self._run(ctx, "n=1", "harness=claude", "guard_ms=0")
            self.assertEqual(r1.returncode, 0, r1.stdout + r1.stderr)
            self.assertIn("acpmux: published attested companion", r1.stdout)
            self.assertIn("tools: cached", r1.stdout)
            self.assertIn("ACPMUX-OVERHEAD-BIN claude 1.0.0", r1.stdout)
            self.assertNotIn("codex", r1.stdout)

            # Verify build-acpmux.sh was never called to build (only --cached-only check)
            build_calls = (ctx["calls"] / "build-acpmux.calls").read_text(encoding="utf-8")
            self.assertNotIn("--output", build_calls)
            self.assertFalse((ctx["calls"] / "submodule.calls").exists(), "ghostty-next submodule should not init on published hit")

            # Verify npm only installed @anthropic-ai/claude-code
            npm_calls = (ctx["calls"] / "npm.calls").read_text(encoding="utf-8").splitlines()
            self.assertEqual(len(npm_calls), 1)
            self.assertIn("@anthropic-ai/claude-code@", npm_calls[0])
            self.assertNotIn("@openai/codex@", npm_calls[0])
            self.assertNotIn("@google/gemini-cli@", npm_calls[0])

            # Second run: warm tools cache hit -> 0 new npm invocations!
            r2 = self._run(ctx, "n=1", "harness=claude", "guard_ms=0")
            self.assertEqual(r2.returncode, 0, r2.stdout + r2.stderr)
            self.assertIn("tools: cache hit", r2.stdout)
            npm_calls_after = (ctx["calls"] / "npm.calls").read_text(encoding="utf-8").splitlines()
            self.assertEqual(len(npm_calls_after), 1, "second run must reuse cached tools without calling npm")

    def test_published_miss_falls_back_to_build_acpmux(self) -> None:
        with tempfile.TemporaryDirectory(prefix="acpmux-ov-miss-") as td:
            ctx = self._setup_repo(Path(td), publish_acpmux=False)
            r = self._run(ctx, "n=1", "harness=claude", "guard_ms=0")
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            build_calls = (ctx["calls"] / "build-acpmux.calls").read_text(encoding="utf-8")
            self.assertIn("--output", build_calls)
            self.assertTrue((ctx["calls"] / "submodule.calls").exists())


if __name__ == "__main__":
    unittest.main()
