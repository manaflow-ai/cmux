#!/usr/bin/env python3
"""The cold-model test for the extension-author recipes (cmuxterm-hq extensions DESIGN.md section 12).

For each page in skills/cmux-extension-author/recipes, a small model (Claude Haiku by default) gets
only that page, in a fresh empty folder, and is told to build the extension it describes and run
`cmux ext dev --once --json` until it passes. Then this script runs `cmux ext dev --once --json`
itself and checks: exit 0 (`ok`), and that the first scene shows the words the page's
`<!-- recipe-check: shows "..." -->` line names. A page a small model fails is a docs bug or an
API bug; the report names the page, the exit code, the errors and the model's last words.

Opt-in: it calls a model, so it never runs in PR CI. It needs:
  - `claude` (Claude Code) on PATH, signed in or with ANTHROPIC_API_KEY / CLAUDE_CODE_OAUTH_TOKEN
    (as scripts/ci/chief-first-turn-cost.sh and .github/workflows/cloud-claude-matrix.yml run it);
  - `cmux` on PATH and a running cmux to load into. With no cmux running, `ext dev --once` exits 3
    after the manifest and build pass; `--no-daemon-ok` counts that as a pass of those two phases.

  python3 scripts/cmux-next/ext-recipe-cold-model.py [--recipe section] [--model haiku]
      [--no-daemon-ok] [--headless] [--keep] [--json]

`--prompts` checks the copy-paste prompts (skills/cmux-extension-author/prompts) instead: the model
gets only the page's prompt, as a person would paste it, and finds the rest with
`cmux customize docs`; the page's prompt-check names the expected scene text or command behavior.
`--headless` checks with `cmux ext dev --once --headless --json`, which loads and renders in this
process, so it needs no running cmux (the scheduled customize-prompts-cold-model workflow runs
`--prompts --headless` on a Linux runner).

Each row also records how the agent got there: `wallSeconds`, `docReads` (its `cmux customize
docs|prompts` calls), `sourceReads` (a file read or search outside its folder: the docs did not say
it), `guesses` (a tool call that came back an error, such as a denied tool, an unknown docs surface or
a failed command, not counting `ext dev`) and `devRuns`. Every source read and every guess is a docs
bug: `docsBugs` is their sum, and `--max-docs-bugs N` fails a page past N.

`--model-stub` runs the same agent, Claude Code, against the shared model stub
(tests/fixtures/model-stub/model_stub.py) on loopback with a made-up login instead of a real model
(Leo: "id rather we just remove all the true calls to models"). The stub plays what a model that
followed the prompt does: it reads `cmux customize docs SURFACE` (the surface the prompt names),
writes the page's answer from tests/fixtures/model-stub/customize-prompts/PAGE/ with Claude Code's
Write tool, runs `cmux ext dev --once --headless --json`, and says done. So the run still proves
the harness (Claude Code's permissions, the tools the prompt allows, the trace counts), that every
prompt's surface has docs in this client, and that a folder like the docs' example passes this
client's `ext dev` and the page's prompt-check; it no longer grades how well a real model reads
the prompt. Each row records `stubRequests` and fails unless every model request carried the
made-up login (the stub logs its SHA-256, cred_sha256).

Exit 0 when every page passes, 1 when one fails, 2 when a tool is missing.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import secrets
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

from ext_prompt_composer import check_composer
from ext_prompt_palette import check_palette
sys.path.append(os.path.join(os.path.dirname(os.path.abspath(__file__)), '.'))
try:
    from safe_log import safe_print  # noqa: E402  (a line in a cleanup path never skips the kill)
except ImportError:  # a copy of this script outside scripts/: the same helper (scripts/cmux-next/safe_log.py)
    def safe_print(*args, **kwargs):
        try:
            print(*args, **kwargs)
        except (BrokenPipeError, OSError, ValueError):
            pass

ROOT = Path(__file__).resolve().parents[2]
RECIPES = ROOT / "skills" / "cmux-extension-author" / "recipes"
PROMPTS = ROOT / "skills" / "cmux-extension-author" / "prompts"
COMMAND_CHECKS = {"command standup note": check_palette, "composer /review": check_composer}
SHOWS = re.compile(r'shows "([^"]+)"')
PROMPT_BLOCK = re.compile(r"```text\n(.*?)\n```", re.S)
DOCS_SURFACE = re.compile(r"`cmux customize docs ([a-z][a-z-]*)`")
STUB = ROOT / "tests" / "fixtures" / "model-stub" / "model_stub.py"
STUB_ANSWERS = ROOT / "tests" / "fixtures" / "model-stub" / "customize-prompts"
# What Claude Code must not take a login from when it runs against the stub.
REAL_LOGIN_ENV = ("CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_BASE_URL",
                  "CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX", "ANTHROPIC_CUSTOM_HEADERS")
TIMEOUT_S = 600

PROMPT = """You are in an empty folder. Build the cmux extension this page describes, in this folder,
by following the page. Write the files it names. Then run `cmux ext dev --once --json` and read its
JSON; if it does not exit 0, fix what `errors` names and run it again, until it exits 0 or you have
tried five times. Do not install packages. Reply with one line: done, or what stopped you.

--- the page ---
{page}
"""


SEARCH = re.compile(r"\b(?:cat|grep|rg|find|head|tail|sed|less)\b")


def trace(stream: str, folder: Path) -> tuple[dict, str]:
    """What the agent did, from Claude Code's stream-json events, and its last words."""
    calls: dict[str, tuple[str, dict]] = {}
    counts = {"docReads": 0, "sourceReads": 0, "guesses": 0, "devRuns": 0}
    said = ""
    inside = str(folder.resolve())
    for line in stream.splitlines():
        try:
            event = json.loads(line)
        except json.JSONDecodeError:
            continue
        if event.get("type") == "result":
            said = str(event.get("result") or "")
        content = (event.get("message") or {}).get("content")
        if not isinstance(content, list):
            continue
        for item in content:
            if not isinstance(item, dict):
                continue
            if item.get("type") == "tool_use":
                name, given = item.get("name", ""), item.get("input") or {}
                calls[item.get("id", "")] = (name, given)
                command = str(given.get("command", ""))
                path = str(given.get("file_path") or given.get("path") or "")
                if name == "Bash" and "cmux customize " in command:
                    counts["docReads"] += 1
                elif name == "Bash" and "cmux ext dev" in command:
                    counts["devRuns"] += 1
                elif name in ("Grep", "Glob") or (name == "Bash" and SEARCH.search(command)):
                    counts["sourceReads"] += 1
                elif name == "Read" and path and not str(Path(path).resolve()).startswith(inside):
                    counts["sourceReads"] += 1
            elif item.get("type") == "tool_result" and item.get("is_error"):
                name, given = calls.get(item.get("tool_use_id", ""), ("", {}))
                if not (name == "Bash" and "cmux ext dev" in str(given.get("command", ""))):
                    counts["guesses"] += 1
    counts["docsBugs"] = counts["sourceReads"] + counts["guesses"]
    return counts, said


def stub_script(page: Path, prompt: str, folder: Path) -> dict:
    """The model stub's script for one prompt: read the docs it names, write the page's answer, check it, say done."""
    answer = STUB_ANSWERS / page.stem
    files = sorted(f for f in answer.rglob("*") if f.is_file()) if answer.is_dir() else []
    if not files:
        raise ValueError(f"no stub answer in {answer.relative_to(ROOT)}")
    surface = DOCS_SURFACE.search(prompt)
    if not surface:
        raise ValueError("the prompt names no `cmux customize docs SURFACE`")
    steps: list[dict] = [{"shell": f"cmux customize docs {surface.group(1)}"}]
    for f in files:
        rel = f.relative_to(answer)
        if rel.parent != Path("."):
            steps.append({"shell": f"mkdir -p {rel.parent}"})
        steps.append({"tool": {"name": "Write", "input": {"file_path": str(folder / rel),
                                                          "content": f.read_text(encoding="utf-8")}}})
    steps.append({"shell": "cmux ext dev --once --headless --json"})
    steps.append({"text": f"done: the model stub wrote {len(files)} files from {answer.relative_to(ROOT)}."})
    return {"version": 1, "steps": steps}


def start_stub(script: dict, work: Path) -> tuple[subprocess.Popen, str, Path]:
    """The shared model stub on loopback for one page; returns the process, its URL and its request log."""
    (work / "script.json").write_text(json.dumps(script), encoding="utf-8")
    ready, log = work / "ready.json", work / "requests.jsonl"
    stub = subprocess.Popen(
        [sys.executable, str(STUB), "--port", "0", "--script", str(work / "script.json"),
         "--log", str(log), "--ready-file", str(ready)],
        stdout=subprocess.DEVNULL, stderr=open(work / "stub.err", "w"))
    deadline = time.monotonic() + 30
    while time.monotonic() < deadline:
        if ready.is_file() and ready.stat().st_size:
            try:
                return stub, json.loads(ready.read_text())["url"], log
            except (ValueError, KeyError):
                pass
        if stub.poll() is not None:
            break
        time.sleep(0.1)
    stub.kill()
    raise RuntimeError(f"the model stub did not start: {(work / 'stub.err').read_text()[-500:]}")


def stub_env(url: str, token: str, config: Path) -> dict:
    """Claude Code's environment against the stub: a made-up login, no real one, its own empty config."""
    env = {k: v for k, v in os.environ.items() if k not in REAL_LOGIN_ENV}
    env.update({"ANTHROPIC_BASE_URL": url, "ANTHROPIC_AUTH_TOKEN": token, "CLAUDE_CONFIG_DIR": str(config),
                "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1", "DISABLE_AUTOUPDATER": "1"})
    return env


def stub_verdict(log: Path, token: str) -> tuple[int, str | None]:
    """How many model requests the stub answered, and why the row fails (None: every one carried the login)."""
    rows = []
    if log.is_file():
        for line in log.read_text(encoding="utf-8").splitlines():
            try:
                rows.append(json.loads(line))
            except ValueError:
                continue
    model = [r for r in rows if r.get("protocol") == "anthropic"]
    if not any(not r.get("side") for r in model):
        return len(model), "Claude Code sent the model stub no turn request"
    want = hashlib.sha256(token.encode()).hexdigest()
    other = [r for r in model if r.get("cred_sha256") != want]
    if other:
        return len(model), f"{len(other)} of {len(model)} model requests did not carry the made-up login"
    return len(model), None


def run_model(prompt: str, folder: Path, model: str, env: dict | None = None) -> tuple[int, str, dict]:
    started = time.monotonic()
    argv = [
        "claude", "-p", prompt,
        "--model", model,
        "--output-format", "stream-json", "--verbose",
        "--allowedTools",
        "Read,Write,Edit,Bash(cmux ext dev:*),Bash(cmux customize docs:*),Bash(cmux customize prompts:*),"
        "Bash(mkdir:*),Bash(ls:*)",
        "--max-turns", "30",
    ]
    try:
        done = subprocess.run(argv, cwd=folder, capture_output=True, text=True, timeout=TIMEOUT_S, env=env)
        code, stream, stderr = done.returncode, done.stdout or "", done.stderr or ""
    except subprocess.TimeoutExpired as expired:
        code, stream = 124, expired.stdout.decode() if isinstance(expired.stdout, bytes) else (expired.stdout or "")
        stderr = f"the model did not finish in {TIMEOUT_S} s"
    counts, said = trace(stream, folder)
    counts["wallSeconds"] = round(time.monotonic() - started, 1)
    return code, (said or stderr).strip()[-2000:], counts


def page_check(page: str, prompts: bool) -> str:
    kind = "prompt" if prompts else "recipe"
    checks = re.findall(rf"^<!-- {kind}-check: (.+) -->$", page, re.MULTILINE)
    if len(checks) == 1:
        check = checks[0]
        if SHOWS.fullmatch(check) or check in COMMAND_CHECKS or (not prompts and check == "loads"):
            return check
    raise ValueError(f"expected one supported {kind}-check, got {checks!r}")


def check(folder: Path, expectation: str, no_daemon_ok: bool, headless: bool,
          *, prompts: bool = False) -> dict:
    argv = ["cmux", "ext", "dev", "--once", "--json"]

    def run(options: list[str]) -> subprocess.CompletedProcess:
        return subprocess.run(argv + options, cwd=folder, capture_output=True, text=True, timeout=300)

    done = run(["--headless"] if headless else ["--no-install", "--remove-on-exit"])
    if prompts and no_daemon_ok and not headless and done.returncode == 3:
        done = run(["--headless"])
    try:
        result = json.loads(done.stdout.strip().splitlines()[-1])
        if not isinstance(result, dict):
            raise ValueError("expected a JSON object")
    except (ValueError, IndexError):
        errors = [done.stderr[-2000:] or "ext dev returned no JSON object"]
        return {"exitCode": done.returncode, "passed": False, "why": "invalid ext dev result",
                "errors": errors, "scene": ""}
    code = done.returncode
    scene = "\n".join(result.get("scene") or [])
    why = None
    if code == 0:
        shows = SHOWS.fullmatch(expectation)
        if shows and shows.group(1) not in scene:
            why = f"the scene does not show {shows.group(1)!r}"
        elif expectation in COMMAND_CHECKS:
            why = COMMAND_CHECKS[expectation](folder)
        elif not shows and expectation != "loads":
            why = f"unknown expectation {expectation!r}"
    elif not (code == 3 and no_daemon_ok and not prompts):
        why = f"exit {code}"
    return {"exitCode": code, "passed": why is None, "why": why, "errors": result.get("errors"), "scene": scene}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--recipe", action="append", help="a page's name (section, widget, ...); default every page")
    parser.add_argument("--model", default="haiku")
    parser.add_argument("--prompts", action="store_true", help="check the copy-paste prompts, not the recipes")
    parser.add_argument("--no-daemon-ok", action="store_true")
    parser.add_argument("--headless", action="store_true", help="check with ext dev --once --headless (no cmux)")
    parser.add_argument("--keep", action="store_true", help="keep each page's folder and print it")
    parser.add_argument("--json", action="store_true")
    parser.add_argument("--model-stub", action="store_true",
                        help="run Claude Code against the shared model stub with a made-up login (--prompts only)")
    parser.add_argument("--max-docs-bugs", type=int, default=None,
                        help="fail a page whose agent read source or guessed more than N times")
    args = parser.parse_args()
    if args.model_stub and not args.prompts:
        safe_print("ext-recipe-cold-model: --model-stub has answers for the prompts only (pass --prompts)", file=sys.stderr)
        return 2

    for tool in ("claude", "cmux"):
        if not shutil.which(tool):
            safe_print(f"ext-recipe-cold-model: {tool} is not on PATH", file=sys.stderr)
            return 2
    pages = sorted(p for p in (PROMPTS if args.prompts else RECIPES).glob("*.md") if p.stem != "README")
    if args.recipe:
        wanted = {name.removesuffix(".md") for name in args.recipe}
        pages = [p for p in pages if p.stem in wanted]
        missing = wanted - {p.stem for p in pages}
        if missing:
            kind = "prompt" if args.prompts else "recipe"
            safe_print(f"ext-recipe-cold-model: no {kind} {', '.join(sorted(missing))}", file=sys.stderr)
            return 2

    report = []
    for page in pages:
        text = page.read_text(encoding="utf-8")
        try:
            expectation = page_check(text, args.prompts)
        except ValueError as error:
            safe_print(f"ext-recipe-cold-model: {page.name}: {error}", file=sys.stderr)
            return 2
        folder = Path(tempfile.mkdtemp(prefix=f"cold-{page.stem}-"))
        if args.prompts:
            block = PROMPT_BLOCK.search(text)
            if not block:
                safe_print(f"ext-recipe-cold-model: {page.name} has no ```text prompt", file=sys.stderr)
                return 2
            prompt = block.group(1) + "\nDo not install packages. End with one line: done, or what stopped you.\n"
        else:
            prompt = PROMPT.format(page=text)
        stub_why = None
        if args.model_stub:
            work = Path(tempfile.mkdtemp(prefix=f"stub-{page.stem}-"))
            try:
                script = stub_script(page, prompt, folder)
            except ValueError as error:
                safe_print(f"ext-recipe-cold-model: {page.name}: {error}", file=sys.stderr)
                return 2
            stub, url, log = start_stub(script, work)
            token = "stub-" + secrets.token_hex(16)
            (work / "claude-config").mkdir()
            try:
                model_exit, said, counts = run_model(prompt, folder, args.model,
                                                     stub_env(url, token, work / "claude-config"))
            finally:
                stub.terminate()
                stub.wait(timeout=10)
            counts["stubRequests"], stub_why = stub_verdict(log, token)
            if args.keep:
                counts["stubLog"] = str(log)
            else:
                shutil.rmtree(work, ignore_errors=True)
        else:
            model_exit, said, counts = run_model(prompt, folder, args.model)
        row = {"recipe": page.stem, "model": "model-stub" if args.model_stub else args.model,
               "modelExit": model_exit, "said": said, **counts}
        row.update(check(folder, expectation, args.no_daemon_ok, args.headless, prompts=args.prompts))
        if stub_why and row["passed"]:
            row["passed"], row["why"] = False, stub_why
        if row["passed"] and args.max_docs_bugs is not None and counts["docsBugs"] > args.max_docs_bugs:
            row["passed"] = False
            row["why"] = f"{counts['docsBugs']} source reads or guesses (at most {args.max_docs_bugs})"
        if args.keep:
            row["folder"] = str(folder)
        else:
            shutil.rmtree(folder, ignore_errors=True)
        report.append(row)
        if not args.json:
            verdict = "pass" if row["passed"] else f"FAIL ({row['why']})"
            verdict += f"  {counts['wallSeconds']} s, {counts['sourceReads']} source reads, {counts['guesses']} guesses"
            safe_print(f"{page.stem}: {verdict}" + (f"  {folder}" if args.keep else ""))
            if not row["passed"]:
                safe_print(f"  errors: {row['errors']}\n  model: {said[-400:]}")
    if args.json:
        safe_print(json.dumps(report, indent=2))
    return 0 if all(r["passed"] for r in report) else 1


if __name__ == "__main__":
    sys.exit(main())
