#!/usr/bin/env python3
"""loop: a warm build slot on a fleet Mac. Push a lane's change, see it running in under a minute.

Leo (2026-12-07): "how are your iteration loops with the debug build? theoretically that can be
incrementally built on that single mac right? then you just get like <1min feedback loops?"

A slot is one checkout on a fleet Mac, with its own warm DerivedData (the live code build,
scripts/live-code/build.sh), its own cargo target, and one side instance of that build
(scripts/cmux-next/side-instance.sh) running in the slot user's GUI session. `loop push` sends a
commit (or the working tree) there and takes the cheapest rung that covers the change:

  swift-live  only edits inside existing CmuxNext Swift files: patch.py compiles them against the
              running build and the app repoints them (seconds, no relaunch)
  rust-swap   only cmux-tui/ Rust: incremental cargo build, the side instance's daemon swapped
              (rust-live.py's Swapper; terminals kept)
  rebuild     anything else: incremental live code build, the side instance remade from it and
              relaunched (its data and sessions are kept: same name, same bundle id)
  none        docs, tests or nothing changed

Verbs (stable; the dev-build router calls them):

  loop setup HOST [--slot NAME] [--branch B] [--cores N] [--ram-gb N] [--placement parked|shown]
        make or repair a slot on HOST (idempotent: each step is skipped when already done)
  loop push [BRANCH | --diff] [--host HOST | --slot HOST/NAME] [--rebuild] [--json]
        BRANCH: that branch's tip (local ref, else fetched from origin on the slot);
        no BRANCH: HEAD, plus uncommitted and untracked files when the tree is dirty (--diff forces that)
  loop status [HOST...] [--json]      every slot: branch, sha, built sha, busy/free, last timing, health
  loop pick [--branch B] [--json]     the slot `push` would use (free first, then same branch, then load)
  loop health [--host HOST | --slot HOST/NAME] [--json]
  loop release [--slot HOST/NAME]     clear a busy mark a killed push left

Hosts come from --host, else LOOP_HOSTS (comma separated), else ~/.config/cmux-loop/hosts (one per
line), else cmux35. A slot never holds a whole Mac (RFD 0106): builds run under `nice` and
`taskpolicy -b` when LOOP_BACKGROUND=1, with xcodebuild and cargo capped at the slot's --cores
(default 6), so the Mac keeps serving fleet work.

`--json` prints one object; push's is
  {"slot", "host", "sha", "rung", "ok", "phases": {name: seconds}, "total_s", "health", "error"}
"""

from __future__ import annotations

import argparse
import fcntl
import hashlib
import json
import os
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

SCRIPT = Path(__file__).resolve()
REMOTE_SCRIPT = "~/.cache/cmux-loop/loop.py"
DEFAULT_HOSTS = ["cmux35"]
FLEET_MIRROR = "/Users/Shared/cmux-build-fleet/git/cmux.git"
FLEET_SUBMODULES = "/Users/Shared/cmux-build-fleet/git/submodules"
ORIGIN = "https://github.com/manaflow-ai/cmux.git"
SSH_OPTS = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "-o", "ControlMaster=auto",
            "-o", "ControlPath=~/.ssh/cm-loop-%C", "-o", "ControlPersist=120"]
# Paths whose changes never reach the running app.
INERT_PREFIXES = ("docs/", "tests/", "tests_v2/", ".github/", "scripts/measure/", "web/")
INERT_SUFFIXES = (".md",)
# A change to any of these needs a clean build, never a slot's incremental one (exit 3; tools/warm-slot's rule).
CLEAN_BUILD = ("Package.swift", "Package.resolved", "*.xcodeproj/*", "project.yml", "*.xcconfig", "*.entitlements",
               "Info.plist")
EXIT_CLEAN = 3
MODES = {"swift-live": "live", "rust-swap": "live", "rebuild": "incremental", "none": "live"}


def log(msg: str) -> None:
    print(f"loop {time.strftime('%H:%M:%S')} {msg}", file=sys.stderr, flush=True)


def run(argv, check=True, capture=True, env=None, cwd=None, timeout=None) -> subprocess.CompletedProcess:
    res = subprocess.run(argv, capture_output=capture, text=True, env=env, cwd=cwd, timeout=timeout)
    if check and res.returncode != 0:
        tail = ((res.stderr or "") + (res.stdout or ""))[-3000:] if capture else ""
        raise RuntimeError(f"{' '.join(map(str, argv[:6]))} exited {res.returncode}: {tail}")
    return res


# ============================================================ client side (an agent's machine)


def hosts_from(args_hosts: list[str] | None) -> list[str]:
    if args_hosts:
        return args_hosts
    if os.environ.get("LOOP_HOSTS"):
        return [h for h in os.environ["LOOP_HOSTS"].split(",") if h]
    return list(dict.fromkeys(DEFAULT_HOSTS + known_hosts()))


def known_hosts() -> list[str]:
    """Hosts this machine set a slot up on (`loop setup` records each)."""
    cfg = Path.home() / ".config/cmux-loop/hosts"
    if not cfg.is_file():
        return []
    return [line.strip() for line in cfg.read_text().splitlines() if line.strip() and not line.startswith("#")]


def remember_host(host: str) -> None:
    if host in known_hosts():
        return
    cfg = Path.home() / ".config/cmux-loop/hosts"
    cfg.parent.mkdir(parents=True, exist_ok=True)
    with cfg.open("a") as fh:
        fh.write(host + "\n")


def remote(host: str, op: list[str], stdin: str | None = None, check=True, stream=False, timeout=None):
    """Run this file's remote verb on HOST, after making sure HOST has this exact file."""
    digest = hashlib.sha256(SCRIPT.read_bytes()).hexdigest()[:16]
    target = f"~/.cache/cmux-loop/loop-{digest}.py"
    install = (f"mkdir -p ~/.cache/cmux-loop && if [ ! -f {target} ]; then cat > {target}.tmp && "
               f"mv {target}.tmp {target}; else cat >/dev/null; fi")
    with SCRIPT.open("rb") as fh:
        subprocess.run(["ssh", *SSH_OPTS, host, install], stdin=fh, check=True, capture_output=True)
    cmd = f"PATH=$HOME/.local/bin:/opt/homebrew/bin:$PATH python3 {target} remote " + " ".join(map(shlex.quote, op))
    if stream:
        return subprocess.run(["ssh", *SSH_OPTS, host, cmd], text=True, input=stdin, timeout=timeout,
                              stdout=subprocess.PIPE, check=check)
    return subprocess.run(["ssh", *SSH_OPTS, host, cmd], text=True, input=stdin, capture_output=True,
                          check=check, timeout=timeout)


def remote_json(host: str, op: list[str], timeout=60):
    res = remote(host, op + ["--json"], check=False, timeout=timeout)
    try:
        return json.loads(res.stdout)
    except ValueError:
        return {"host": host, "error": (res.stderr or res.stdout or "").strip()[-500:] or f"exit {res.returncode}"}


def all_slots(hosts: list[str]) -> list[dict]:
    slots = []
    for host in hosts:
        out = remote_json(host, ["status"], timeout=30)
        if isinstance(out, dict) and "slots" in out:
            for s in out["slots"]:
                s["host"] = host
                s["load"] = out.get("load")
                slots.append(s)
        else:
            slots.append({"host": host, "slot": None, "error": out.get("error") if isinstance(out, dict) else str(out)})
    return slots


def choose(slots: list[dict], branch: str | None) -> dict | None:
    ready = [s for s in slots if s.get("slot") and s.get("ready")]
    if not ready:
        return None
    def key(s):
        return (s.get("busy", False), s.get("branch") != branch, (s.get("load") or [99])[0])
    return sorted(ready, key=key)[0]


def resolve_slot(args) -> tuple[str, str]:
    if getattr(args, "slot", None):
        host, _, name = args.slot.partition("/")
        return host, name or "a"
    if getattr(args, "host", None):
        return args.host, "a"
    pick = choose(all_slots(hosts_from(None)), getattr(args, "branch", None))
    if not pick:
        raise SystemExit("loop: no ready slot; `loop setup HOST` makes one")
    return pick["host"], pick["slot"]


def snapshot_commit(repo: Path) -> str:
    """HEAD plus tracked edits and untracked (not ignored) files, as one commit object; HEAD when clean."""
    head = run(["git", "-C", str(repo), "rev-parse", "HEAD"]).stdout.strip()
    dirty = run(["git", "-C", str(repo), "status", "--porcelain", "--untracked-files=normal",
                 "--ignore-submodules=all"]).stdout.strip()
    if not dirty:
        return head
    with tempfile.TemporaryDirectory() as tmp:
        # A copy of the real index keeps its skip-worktree bits, so a sparse checkout's absent files stay
        # as HEAD has them instead of reading as deleted.
        index = Path(run(["git", "-C", str(repo), "rev-parse", "--git-path", "index"]).stdout.strip())
        if not index.is_absolute():
            index = repo / index
        shutil.copy2(index, Path(tmp) / "index")
        env = dict(os.environ, GIT_INDEX_FILE=str(Path(tmp) / "index"))
        run(["git", "-C", str(repo), "add", "-A", "--", ".", ":(exclude,glob)**/node_modules/**"], env=env)
        tree = run(["git", "-C", str(repo), "write-tree"], env=env).stdout.strip()
    return run(["git", "-C", str(repo), "commit-tree", tree, "-p", head, "-m", "loop: working tree"]).stdout.strip()


def cmd_push(args) -> int:
    t0 = time.monotonic()
    phases: dict[str, float] = {}
    top = run(["git", "rev-parse", "--show-toplevel"], check=False)
    repo = Path(top.stdout.strip()) if top.returncode == 0 else None
    branch_name = args.branch
    fetch_ref = None
    want_sha = args.sha or None
    if branch_name and not args.diff:
        sha = None
        if repo:
            local = run(["git", "-C", str(repo), "rev-parse", "--verify", "--quiet",
                         f"{want_sha or branch_name}^{{commit}}"], check=False)
            sha = local.stdout.strip() if local.returncode == 0 else None
        if not sha:
            fetch_ref = branch_name
    elif not repo:
        raise SystemExit("loop push: not in a git checkout; name a branch")
    else:
        sha = snapshot_commit(repo)
        branch_name = run(["git", "-C", str(repo), "rev-parse", "--abbrev-ref", "HEAD"]).stdout.strip()
    args.branch = branch_name
    host, slot = resolve_slot(args)
    phases["pick"] = round(time.monotonic() - t0, 2)
    t = time.monotonic()
    if sha:
        checkout = f"Projects/cmux-warm/slot-{slot}"
        res = subprocess.run(["git", "-C", str(repo), "push", "--force", "--no-verify", "--quiet",
                              f"{host}:{checkout}", f"{sha}:refs/loop/incoming"],
                             env=dict(os.environ, GIT_SSH_COMMAND="ssh " + " ".join(SSH_OPTS)),
                             capture_output=True, text=True)
        if res.returncode != 0:
            raise SystemExit(f"loop: git push to {host}:{checkout} failed: {res.stderr.strip()[-800:]}")
    phases["send"] = round(time.monotonic() - t, 2)
    op = ["apply", "--slot", slot, "--branch", branch_name or ""]
    op += ["--sha", sha] if sha else ["--fetch", fetch_ref] + (["--want-sha", want_sha] if want_sha else [])
    if args.rebuild or args.bundle:
        op.append("--rebuild")
    if args.background:
        op.append("--background")
    log(f"{host}/{slot}: applying {(sha or fetch_ref)[:12]} ({branch_name})")
    res = remote(host, op + ["--json"], check=False, stream=True, timeout=3600)
    try:
        out = json.loads(res.stdout.strip().splitlines()[-1])
    except (ValueError, IndexError):
        out = {"ok": False, "error": f"remote apply exited {res.returncode}", "phases": {}}
    if res.returncode == EXIT_CLEAN:
        out["needs_clean"] = True
    out["phases"] = {**phases, **out.get("phases", {})}
    out["total_s"] = out["seconds"] = round(time.monotonic() - t0, 2)
    out["host"] = host
    if args.json:
        print(json.dumps(out))
    else:
        print_push(out)
    if out.get("needs_clean"):
        return EXIT_CLEAN
    return 0 if out.get("ok") else 1


def print_push(out: dict) -> None:
    print(f"{out.get('host')}/{out.get('slot')}  {str(out.get('sha', ''))[:12]}  rung={out.get('rung')}  "
          f"{'ok' if out.get('ok') else 'FAILED'}  total {out.get('total_s')} s")
    for name, secs in out.get("phases", {}).items():
        print(f"  {name:<16} {secs:>7.2f} s")
    h = out.get("health") or {}
    print(f"  health: {'ok' if h.get('ok') else 'NOT OK'} {h.get('detail', '')}")
    if out.get("error"):
        print(f"  error: {out['error']}")


def cmd_status(args) -> int:
    slots = all_slots(hosts_from(args.hosts))
    if args.json:
        print(json.dumps({"slots": slots}))
        return 0
    for s in slots:
        if not s.get("slot"):
            print(f"{s['host']}: no slot ({s.get('error') or 'none set up'})")
            continue
        last = s.get("last") or {}
        print(f"{s['host']}/{s['slot']}  {'BUSY ' + str(s.get('owner')) if s.get('busy') else 'free'}  "
              f"{s.get('branch')} @ {str(s.get('sha'))[:12]} (built {str(s.get('built_sha'))[:12]})  "
              f"last: {last.get('rung')} {last.get('total_s')} s  load {s.get('load')}")
    return 0


def cmd_pick(args) -> int:
    pick = choose(all_slots(hosts_from(None)), args.branch)
    print(json.dumps(pick) if args.json else (f"{pick['host']}/{pick['slot']}" if pick else "none"))
    return 0 if pick else 1


def cmd_setup(args) -> int:
    op = ["setup", "--slot", args.slot, "--cores", str(args.cores), "--ram-gb", str(args.ram_gb),
          "--placement", args.placement]
    if args.branch:
        op += ["--branch", args.branch]
    remember_host(args.host)
    res = remote(args.host, op + (["--json"] if args.json else []), check=False, stream=True, timeout=7200)
    if res.stdout:
        print(res.stdout, end="")
    return res.returncode


def cmd_health(args) -> int:
    host, slot = resolve_slot(args)
    out = remote_json(host, ["health", "--slot", slot])
    print(json.dumps(out) if args.json else f"{host}/{slot}: {'ok' if out.get('ok') else 'NOT OK'} {out.get('detail', out.get('error', ''))}")
    return 0 if out.get("ok") else 1


def cmd_release(args) -> int:
    host, slot = resolve_slot(args)
    res = remote(host, ["release", "--slot", slot], check=False)
    print(res.stdout or res.stderr, end="")
    return res.returncode


# ============================================================ remote side (the slot's Mac)


def slot_paths(slot: str) -> dict[str, Path]:
    home = Path.home()
    cache = home / "Library/Caches/cmux-warm" / f"slot-{slot}"
    return {
        "checkout": home / "Projects/cmux-warm" / f"slot-{slot}",
        "cache": cache,
        "state": cache / "state.json",
        "lock": cache / "busy.lock",
        "dd": cache / "dd-live",
        "build": cache / "live-build",
        "cargo": cache / "cargo-target",
        "bin": cache / "bin",
        "rust": cache / "rust-live",
        "log": cache / "loop.log",
    }


def side_name(slot: str) -> str:
    return f"warm-{slot}"


def load_state(p) -> dict:
    try:
        return json.loads(p["state"].read_text())
    except (OSError, ValueError):
        return {}


def save_state(p, state: dict) -> None:
    p["cache"].mkdir(parents=True, exist_ok=True)
    tmp = p["state"].with_suffix(".tmp")
    tmp.write_text(json.dumps(state, indent=2))
    tmp.replace(p["state"])


def build_env(p, state) -> dict:
    """The environment every build step runs in: capped jobs, the xcodebuild shim first on PATH."""
    cores = int(state.get("cores") or 6)
    env = dict(os.environ)
    env["PATH"] = f"{p['bin']}:{Path.home()}/.local/bin:/opt/homebrew/bin:{env.get('PATH', '')}"
    env["CARGO_BUILD_JOBS"] = str(cores)
    env["CARGO_TARGET_DIR"] = str(p["cargo"])
    env["CMUX_LIVE_CODE_DERIVED_DATA"] = str(p["dd"])
    env["CMUX_TUI_TREE_WAIT_SECONDS"] = "0"
    if state.get("daemons") == "local":
        env["CMUX_NEXT_TUI_BIN"] = str(p["cargo"] / "debug/cmux-tui")
        env["CMUX_NEXT_ACPMUX_BIN"] = str(p["cargo"] / "debug/acpmux")
    env.setdefault("CMUX_RELOAD_NO_GLOBAL_CLI_LINKS", "1")
    return env


def low_priority(argv: list[str]) -> list[str]:
    prefix = ["nice", "-n", "10"]
    if os.environ.get("LOOP_BACKGROUND") == "1":
        prefix = ["taskpolicy", "-b"] + prefix
    return prefix + argv


CAS_ROOT = Path(os.environ.get("LOOP_CAS_ROOT", "/Users/Shared/cmux-warm/cas"))


def write_shim(p, cores: int) -> None:
    """xcodebuild on the slot's PATH: the real one with -jobs capped to the slot's cores (RFD 0106) and,
    unless LOOP_CAS=0, the compilation cache on with one CAS per Mac that every slot reads and fills
    (hq docs/findings/2026-12-05-xcode-path-keyed-state.md): scripts/ci/fleet-compilation-cache.sh's
    prefix maps, with this slot's DerivedData mapped too, so a job one slot compiled replays in every
    other slot's build at once, whatever its seat path."""
    p["bin"].mkdir(parents=True, exist_ok=True)
    real = run(["xcrun", "--find", "xcodebuild"]).stdout.strip() or "/usr/bin/xcodebuild"
    cas = "" if os.environ.get("LOOP_CAS") == "0" else str(CAS_ROOT)
    if cas:
        CAS_ROOT.mkdir(parents=True, exist_ok=True)
        try:
            CAS_ROOT.chmod(0o2775)
        except OSError:
            pass
    shim = p["bin"] / "xcodebuild"
    body = f"""#!/bin/bash
# loop.py's xcodebuild for slot {p['cache'].name}: capped jobs, the Mac's shared compilation cache.
real={shlex.quote(real)}
case " $* " in
  *" -version "*|*" -showsdks "*|*" -list "*|*" -showBuildSettings "*|*" -find"*|*" -resolvePackageDependencies "*) exec "$real" "$@" ;;
esac
extra=(-jobs {cores})
cas={shlex.quote(cas)}
script={shlex.quote(str(p['checkout']))}/scripts/ci/fleet-compilation-cache.sh
if [[ -n "$cas" && -x "$script" ]]; then
  extra+=(COMPILATION_CACHE_ENABLE_CACHING=YES "COMPILATION_CACHE_CAS_PATH=$cas")
  while IFS= read -r s; do [[ -n "$s" ]] && extra+=("$s"); done < <(
    CMUX_CI_FLEET_CACHE_OFF=1 CMUX_FLEET_CAS_DERIVED_DATA={shlex.quote(str(p['dd']))} "$script" 2>/dev/null)
fi
exec "$real" "${{extra[@]}}" "$@"
"""
    if not shim.is_file() or shim.read_text() != body:
        shim.write_text(body)
        shim.chmod(0o755)


def side(p, *args, check=True, timeout=600) -> subprocess.CompletedProcess:
    return run([str(p["checkout"] / "scripts/cmux-next/side-instance.sh"), *args], check=check, timeout=timeout,
               cwd=p["checkout"])


def health(p, slot: str) -> dict:
    t = time.monotonic()
    res = side(p, "cli", side_name(slot), "--", "ping", check=False, timeout=30)
    ok = res.returncode == 0 and "PONG" in (res.stdout or "").upper()
    detail = (res.stdout or res.stderr or "").strip().splitlines()
    return {"ok": ok, "detail": (detail[-1] if detail else "")[:200], "seconds": round(time.monotonic() - t, 2)}


def git(p, *args, check=True) -> str:
    return run(["git", "-C", str(p["checkout"]), *args], check=check).stdout.strip()


def ensure_checkout(p, branch: str | None) -> None:
    co = p["checkout"]
    if not (co / ".git").exists():
        co.parent.mkdir(parents=True, exist_ok=True)
        if Path(FLEET_MIRROR).is_dir():
            log(f"clone from the fleet mirror {FLEET_MIRROR}")
            run(["git", "clone", "--reference", FLEET_MIRROR, "--dissociate", "--no-checkout",
                 "--branch", "feat-cmux-next", FLEET_MIRROR, str(co)], timeout=1800)
            git(p, "remote", "set-url", "origin", ORIGIN)
        else:
            log("no fleet mirror here: a blobless clone from GitHub")
            run(["git", "clone", "--filter=blob:none", "--no-checkout", "--branch", "feat-cmux-next", ORIGIN, str(co)],
                timeout=3600)
        git(p, "config", "receive.denyCurrentBranch", "ignore")
    if branch:
        run(["git", "-C", str(co), "fetch", "--no-recurse-submodules", "origin", f"+{branch}:refs/remotes/origin/{branch}"],
            timeout=600)
        sha = git(p, "rev-parse", f"refs/remotes/origin/{branch}")
        checkout_sha(p, sha)


def checkout_sha(p, sha: str) -> None:
    git(p, "checkout", "--force", "--quiet", "--detach", sha)
    sync_submodules(p)


def sync_submodules(p) -> None:
    co = p["checkout"]
    for name in ("ghostty", "ghostty-next", "homebrew-cmux"):
        mirror = Path(FLEET_SUBMODULES) / f"{name}.git"
        if mirror.is_dir():
            git(p, "config", f"submodule.{name}.url", str(mirror), check=False)
    run(["git", "-C", str(co), "-c", "protocol.file.allow=always", "submodule", "update", "--init", "--quiet"],
        check=False, timeout=1200)


def changed_files(p, old: str, new: str) -> list[tuple[str, str]]:
    out = git(p, "diff", "--name-status", "--no-renames", old, new)
    rows = []
    for line in out.splitlines():
        status, _, path = line.partition("\t")
        rows.append((status[:1], path))
    return rows


def live_swift_module(path: str) -> bool:
    """A Swift file of a CmuxNext module: Packages/<platform>/<package>/Sources/CmuxNext<Module>/..."""
    parts = path.split("/")
    if not path.endswith(".swift") or parts[0] != "Packages" or "Sources" not in parts:
        return False
    at = parts.index("Sources") + 1
    return at < len(parts) - 1 and parts[at].startswith("CmuxNext")


def classify(rows: list[tuple[str, str]]) -> str:
    live = [r for r in rows if not (r[1].startswith(INERT_PREFIXES) or r[1].endswith(INERT_SUFFIXES))]
    if not live:
        return "none"
    if all(s == "M" and live_swift_module(f) for s, f in live):
        return "swift-live"
    if all(f.startswith("cmux-tui/") and (f.endswith(".rs") or f.endswith("Cargo.toml") or f.endswith("Cargo.lock"))
           for _, f in live):
        return "rust-swap"
    return "rebuild"


def resolve_daemons(p, state) -> str:
    """cmux-tui and acpmux for the checked-out tree: the cmux-tui artifacts workflow's published build when
    the tree has one (the audit, hq docs/findings/2026-12-05-xcode-ci-cache-audit.md: 56 of 100 Debug
    compiles rebuilt acpmux from source, 12 min a job), else this slot's own incremental cargo build: a lane's
    unpublished Rust has no artifact, and that build is the Rust edit's loop."""
    env = build_env(p, dict(state, daemons=None))
    res = run([str(p["checkout"] / "scripts/cmux-next/resolve-acpmux.sh"), "--repo", str(p["checkout"])],
              check=False, env=env, cwd=p["checkout"], timeout=300)
    if res.returncode == 0 and res.stdout.strip():
        state["daemons"] = "artifact"
    else:
        state["daemons"] = "local"
        cargo_build(p, state)
    return state["daemons"]


def cargo_build(p, state) -> None:
    env = build_env(p, state)
    run(low_priority(["cargo", "build", "-j", str(state.get("cores") or 6), "--message-format=short", "--profile",
                      "dev", "-p", "cmux-tui", "-p", "acpmux", "--bins"]), cwd=p["checkout"] / "cmux-tui", env=env,
        timeout=3600)


def cas_counts(log: Path) -> dict:
    """Compilation cache hits and misses from the build's diagnostic remarks."""
    hits = misses = 0
    try:
        with log.open(errors="replace") as fh:
            for line in fh:
                # Xcode 27.2: "note: local cache hit for key: llvmcas://..." / "... cache miss for key: ...".
                if "cache hit for key" in line:
                    hits += 1
                elif "cache miss for key" in line:
                    misses += 1
    except OSError:
        pass
    return {"hits": hits, "misses": misses}


def live_build(p, state) -> str:
    env = build_env(p, state)
    res = run(low_priority([str(p["checkout"] / "scripts/live-code/build.sh"), str(p["build"]), f"warm-{state['slot']}"]),
              cwd=p["checkout"], env=env, check=False, timeout=5400)
    (p["cache"] / "build.out").write_text((res.stdout or "") + (res.stderr or ""))
    app = (res.stdout or "").strip().splitlines()[-1] if res.stdout and res.stdout.strip() else ""
    if res.returncode != 0 or not app or not Path(app).is_dir():
        tail = "\n".join(((res.stderr or "") + (res.stdout or "")).splitlines()[-30:])
        raise RuntimeError(f"live code build failed:\n{tail}")
    state["cas"] = cas_counts(p["build"] / "xcodebuild.log")
    return app


def remake_side(p, state, app: str, placement: str) -> None:
    name = side_name(state["slot"])
    side(p, "stop", name, check=False, timeout=120)
    side(p, "make", name, "--from", app, "--live-code", "--label", f"cmux warm {state['slot']}", timeout=600)
    side(p, "launch", name, f"--{placement}", timeout=300)
    live = side_live_dir(p, state)
    # Patches belong to the build they were compiled against: a remade copy starts from its own code.
    if live.is_dir():
        old = live / "old"
        old.mkdir(exist_ok=True)
        for f in live.glob("patch-*"):
            f.replace(old / f.name)


def side_live_dir(p, state) -> Path:
    path = side(p, "path", side_name(state["slot"]), check=False).stdout.strip()
    return Path(path).parent / "live-code" if path else Path("/nonexistent")


def wait_healthy(p, slot: str, deadline_s: float = 120) -> dict:
    end = time.monotonic() + deadline_s
    h = {"ok": False}
    while time.monotonic() < end:
        h = health(p, slot)
        if h["ok"]:
            return h
        time.sleep(1)
    return h


def swift_patch(p, state, files: list[str]) -> dict:
    live = side_live_dir(p, state)
    log_path = live / "live-code.log"
    before = log_path.stat().st_size if log_path.is_file() else 0
    res = run(["python3", str(p["checkout"] / "scripts/live-code/patch.py"), "--log", str(p["build"] / "xcodebuild.log"),
               "--live", str(live), "--jobs", str(state.get("cores") or 6),
               *[str(p["checkout"] / f) for f in files]], check=False, timeout=600, cwd=p["checkout"])
    line = next((l for l in (res.stdout + res.stderr).splitlines() if l.startswith("patch.py: ") and "total_s=" in l), "")
    if res.returncode != 0 or not line:
        return {"ok": False, "why": "compile: " + "\n".join((res.stderr or res.stdout).splitlines()[-15:])}
    name = Path(line.split()[1]).stem
    end = time.monotonic() + 30
    while time.monotonic() < end:
        text = log_path.read_text(errors="replace")[before:] if log_path.is_file() else ""
        for l in text.splitlines():
            if name in l and "applied" in l:
                return {"ok": True, "patch": name, "detail": line}
            if name in l and "refused" in l:
                return {"ok": False, "why": l.strip()}
        time.sleep(0.05)
    return {"ok": False, "why": f"the app did not answer {name} in 30 s"}


def rust_swap(p, state) -> dict:
    sys.path.insert(0, str(p["checkout"] / "scripts/cmux-next"))
    import importlib.util
    spec = importlib.util.spec_from_file_location("rust_live", p["checkout"] / "scripts/cmux-next/rust-live.py")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    gen = p["rust"] / "gen" / time.strftime("%Y%m%d-%H%M%S")
    gen.mkdir(parents=True, exist_ok=True)
    staged = gen / "cmux-tui"
    shutil.copy2(p["cargo"] / "debug/cmux-tui", staged)
    env_lines = side(p, "cli-env", side_name(state["slot"])).stdout
    env = dict(os.environ)
    for line in env_lines.splitlines():
        line = line.strip()
        if line.startswith("export "):
            k, _, v = line[len("export "):].partition("=")
            env[k] = shlex.split(v)[0] if v else ""
        elif line.startswith("unset "):
            for k in line[len("unset "):].split():
                env.pop(k, None)
    os.environ.update({k: v for k, v in env.items()})
    for k in set(os.environ) - set(env):
        os.environ.pop(k, None)
    swapper = mod.Swapper(None, None, env=env, state=p["rust"])
    steps = swapper.swap({"cmux-tui": staged})
    return {"ok": True, "steps": steps}


class Busy:
    def __init__(self, p, state, owner: str):
        self.p, self.state, self.owner = p, state, owner

    def __enter__(self):
        self.p["cache"].mkdir(parents=True, exist_ok=True)
        self.fh = self.p["lock"].open("a")
        try:
            fcntl.flock(self.fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise SystemExit(json.dumps({"ok": False, "error": f"slot busy ({self.state.get('owner')})"}))
        self.state.update(busy=True, owner=self.owner, busy_since=time.time())
        save_state(self.p, self.state)
        return self

    def __exit__(self, *exc):
        self.state.update(busy=False, busy_since=None)
        save_state(self.p, self.state)
        fcntl.flock(self.fh, fcntl.LOCK_UN)


def remote_setup(args) -> int:
    p = slot_paths(args.slot)
    state = load_state(p)
    state.update(slot=args.slot, cores=args.cores, ram_gb=args.ram_gb, placement=args.placement,
                 checkout=str(p["checkout"]), user=os.environ.get("USER"))
    phases = {}
    with Busy(p, state, f"setup by {os.environ.get('SSH_CLIENT', 'local').split()[0]}"):
        t = time.monotonic()
        console = run(["stat", "-f", "%Su", "/dev/console"], check=False).stdout.strip()
        sessions = run(["who"], check=False).stdout
        if f"{os.environ.get('USER')} " not in sessions or "console" not in sessions:
            raise SystemExit(f"loop setup: {os.environ.get('USER')} has no GUI login session here; a side instance needs one")
        state["console_user"] = console
        write_shim(p, args.cores)
        fresh = not (p["checkout"] / ".git").exists()
        ensure_checkout(p, args.branch if (args.branch and (fresh or args.branch != state.get("branch"))) else None)
        if fresh and not args.branch:
            checkout_sha(p, git(p, "rev-parse", "refs/remotes/origin/feat-cmux-next"))
        if args.branch:
            state["branch"] = args.branch
        state["sha"] = git(p, "rev-parse", "HEAD")
        phases["checkout"] = round(time.monotonic() - t, 2)
        t = time.monotonic()
        resolve_daemons(p, state)
        phases["daemons"] = round(time.monotonic() - t, 2)
        t = time.monotonic()
        if not p["dd"].exists():
            phases["restore_base"] = restore_base(p)
        need_build = state.get("built_sha") != state["sha"] or not Path(state.get("app") or "/nonexistent").is_dir()
        if need_build:
            state["app"] = live_build(p, state)
            state["built_sha"] = state["sha"]
            state["patched"] = []
        phases["live_build"] = round(time.monotonic() - t, 2)
        snapshot_base(p, state)
        t = time.monotonic()
        h = health(p, args.slot)
        if need_build or not h["ok"]:
            remake_side(p, state, state["app"], args.placement)
            h = wait_healthy(p, args.slot)
        phases["side_instance"] = round(time.monotonic() - t, 2)
        state["health"] = h
        state["ready"] = h["ok"]
        state["setup"] = {"phases": phases, "ts": time.time()}
    out = {"slot": args.slot, "ok": h["ok"], "phases": phases, "cas": state.get("cas"), "health": h, "state": state}
    print(json.dumps(out) if args.json else json.dumps(out, indent=2))
    return 0 if h["ok"] else 1


def snapshot_base(p, state) -> None:
    """An APFS clone of this seat's DerivedData at a feat-cmux-next tip (base-SHA), so this seat can start
    over from the base instead of cold. A clone is warm only at the seat it was made at
    (hq docs/findings/2026-12-05-xcode-path-keyed-state.md); other seats get the base's work from the CAS."""
    tip = git(p, "rev-parse", "--verify", "--quiet", "refs/remotes/origin/feat-cmux-next", check=False)
    if not tip or state.get("built_sha") != tip:
        return
    snaps = p["cache"] / "snapshots"
    snaps.mkdir(exist_ok=True)
    target = snaps / f"base-{tip[:12]}"
    if not target.exists():
        run(["cp", "-c", "-R", str(p["dd"]), str(target)], check=False, timeout=600)
        state["base_snapshot"] = str(target)


def restore_base(p) -> float:
    t = time.monotonic()
    snaps = sorted((p["cache"] / "snapshots").glob("base-*"), key=lambda d: d.stat().st_mtime)
    if snaps:
        run(["cp", "-c", "-R", str(snaps[-1]), str(p["dd"])], check=False, timeout=600)
    return round(time.monotonic() - t, 2)


class CleanBuild(Exception):
    pass


def needs_clean(files: list[str]) -> list[str]:
    import fnmatch
    return [f for f in files if any(fnmatch.fnmatch(f, pat) or fnmatch.fnmatch(f.rsplit("/", 1)[-1], pat)
                                    for pat in CLEAN_BUILD)]


def remote_apply(args) -> int:
    p = slot_paths(args.slot)
    state = load_state(p)
    if not state.get("ready") and not state.get("app"):
        print(json.dumps({"ok": False, "slot": args.slot, "error": "slot not set up; loop setup HOST"}))
        return 1
    phases: dict[str, float] = {}
    out: dict = {"slot": args.slot, "ok": False, "phases": phases}
    T = time.monotonic()
    with Busy(p, state, args.branch or "?"):
        try:
            t = time.monotonic()
            if args.fetch:
                run(["git", "-C", str(p["checkout"]), "fetch", "--no-recurse-submodules", "origin",
                     f"+{args.fetch}:refs/remotes/origin/{args.fetch}"], timeout=600)
                sha = git(p, "rev-parse", f"refs/remotes/origin/{args.fetch}")
                if args.want_sha and not sha.startswith(args.want_sha):
                    raise RuntimeError(f"origin/{args.fetch} is at {sha[:12]}, not {args.want_sha[:12]}")
            else:
                sha = args.sha
            out["sha"] = sha
            clean = needs_clean([f for _, f in changed_files(p, state["built_sha"], sha)])
            if clean:
                out.update(needs_clean=clean[:10], mode="clean", error=f"needs a clean build: {', '.join(clean[:3])}")
                raise CleanBuild()
            if args.background:
                os.environ["LOOP_BACKGROUND"] = "1"
            old_pins = git(p, "ls-tree", "HEAD", "ghostty", "ghostty-next", "homebrew-cmux", check=False)
            git(p, "checkout", "--force", "--quiet", "--detach", sha)
            if git(p, "ls-tree", "HEAD", "ghostty", "ghostty-next", "homebrew-cmux", check=False) != old_pins:
                sync_submodules(p)
            state.update(sha=sha, branch=args.branch or state.get("branch"))
            out["sha"] = sha
            phases["checkout"] = round(time.monotonic() - t, 2)
            rows = changed_files(p, state["built_sha"], sha)
            rung = "rebuild" if args.rebuild else classify(rows)
            # Rust edits since the build ride with Swift ones only by a rebuild.
            out["rung"] = rung
            out["files"] = len(rows)
            if rung == "swift-live":
                files = sorted(f for s, f in rows if s == "M" and live_swift_module(f))
                t = time.monotonic()
                res = swift_patch(p, state, files)
                phases["patch"] = round(time.monotonic() - t, 2)
                if res["ok"]:
                    out["patch"] = res.get("detail")
                    state["patched"] = files
                else:
                    out["fallback"] = res["why"][-600:]
                    rung = out["rung"] = "rebuild"
            elif rung == "rust-swap":
                t = time.monotonic()
                state["daemons"] = "local"
                cargo_build(p, state)
                phases["cargo"] = round(time.monotonic() - t, 2)
                t = time.monotonic()
                try:
                    res = rust_swap(p, state)
                    out["swap"] = res.get("steps")
                except Exception as e:  # noqa: BLE001 - any swap failure takes the rebuild
                    out["fallback"] = f"swap: {e}"[-600:]
                    rung = out["rung"] = "rebuild"
                phases["swap"] = round(time.monotonic() - t, 2)
            if rung == "rebuild":
                t = time.monotonic()
                resolve_daemons(p, state)
                phases["daemons"] = round(time.monotonic() - t, 2)
                t = time.monotonic()
                app = live_build(p, state)
                phases["build"] = round(time.monotonic() - t, 2)
                out["cas"] = state.get("cas")
                t = time.monotonic()
                remake_side(p, state, app, state.get("placement") or "parked")
                phases["relaunch"] = round(time.monotonic() - t, 2)
                state.update(app=app, built_sha=sha, patched=[])
            t = time.monotonic()
            h = wait_healthy(p, args.slot, 120)
            phases["health"] = round(time.monotonic() - t, 2)
            out["health"] = h
            out["ok"] = h["ok"]
            out["app_path"] = state.get("app")
        except CleanBuild:
            pass
        except Exception as e:  # noqa: BLE001 - reported to the caller as JSON
            out["error"] = str(e)[-2000:]
        out["total_s"] = out["seconds"] = round(time.monotonic() - T, 2)
        out["mode"] = out.get("mode") or MODES.get(out.get("rung") or "", "incremental")
        state["last"] = {k: out.get(k) for k in ("sha", "rung", "ok", "phases", "total_s", "error")}
        state["last"]["ts"] = time.time()
        state["health"] = out.get("health")
        with (p["cache"] / "history.jsonl").open("a") as fh:
            fh.write(json.dumps(state["last"]) + "\n")
    print(json.dumps(out))
    if out.get("needs_clean"):
        return EXIT_CLEAN
    return 0 if out["ok"] else 1


def remote_status(args) -> int:
    root = Path.home() / "Library/Caches/cmux-warm"
    slots = []
    for d in sorted(root.glob("slot-*")):
        p = slot_paths(d.name[len("slot-"):])
        state = load_state(p)
        if not state:
            continue
        # A busy mark whose lock nobody holds is a killed push: report it free.
        if state.get("busy") and p["lock"].exists():
            with p["lock"].open("a") as fh:
                try:
                    fcntl.flock(fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    fcntl.flock(fh, fcntl.LOCK_UN)
                    state["busy"] = False
                except BlockingIOError:
                    pass
        state["running"] = health(p, state["slot"])["ok"] if not args.fast else None
        state["state"] = ("busy" if state.get("busy") else "free" if state.get("ready") and state["running"] is not False
                          else "down" if state.get("ready") else "setup")
        state["mode"] = MODES.get((state.get("last") or {}).get("rung") or "", "incremental")
        state["app_path"] = state.get("app")
        stamp = (state.get("last") or {}).get("ts") or (state.get("setup") or {}).get("ts")
        state["updated_at"] = stamp
        slots.append(state)
    out = {"host": os.uname().nodename, "load": list(os.getloadavg()), "cores": os.cpu_count(), "slots": slots}
    print(json.dumps(out) if args.json else json.dumps(out, indent=2))
    return 0


def remote_health(args) -> int:
    p = slot_paths(args.slot)
    h = health(p, args.slot)
    print(json.dumps(h))
    return 0 if h["ok"] else 1


def remote_release(args) -> int:
    p = slot_paths(args.slot)
    state = load_state(p)
    with p["lock"].open("a") as fh:
        try:
            fcntl.flock(fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            print(f"slot-{args.slot}: a push is running (pid holds the lock); not released")
            return 1
        state.update(busy=False, busy_since=None)
        save_state(p, state)
    print(f"slot-{args.slot}: free")
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(prog="loop", description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="verb", required=True)

    s = sub.add_parser("setup")
    s.add_argument("host")
    s.add_argument("--slot", default="a")
    s.add_argument("--branch")
    s.add_argument("--cores", type=int, default=6)
    s.add_argument("--ram-gb", type=int, default=12)
    s.add_argument("--placement", choices=["parked", "shown"], default="parked")
    s.add_argument("--json", action="store_true")
    s.set_defaults(fn=cmd_setup)

    s = sub.add_parser("push")
    s.add_argument("branch", nargs="?")
    s.add_argument("--diff", action="store_true")
    s.add_argument("--host")
    s.add_argument("--slot")
    s.add_argument("--rebuild", action="store_true")
    s.add_argument("--sha", help="the commit REF must be at (checked on the slot)")
    s.add_argument("--bundle", action="store_true", help="an incremental build, never a live patch: app_path is a built app")
    s.add_argument("--background", action="store_true", help="build at background QoS (taskpolicy -b) on the slot")
    s.add_argument("--json", action="store_true")
    s.set_defaults(fn=cmd_push)

    s = sub.add_parser("status")
    s.add_argument("hosts", nargs="*")
    s.add_argument("--json", action="store_true")
    s.set_defaults(fn=cmd_status)

    s = sub.add_parser("pick")
    s.add_argument("--branch")
    s.add_argument("--json", action="store_true")
    s.set_defaults(fn=cmd_pick)

    for name, fn in (("health", cmd_health), ("release", cmd_release)):
        s = sub.add_parser(name)
        s.add_argument("--host")
        s.add_argument("--slot")
        s.add_argument("--json", action="store_true")
        s.set_defaults(fn=fn)

    r = sub.add_parser("remote", help=argparse.SUPPRESS)
    rsub = r.add_subparsers(dest="op", required=True)
    s = rsub.add_parser("setup")
    s.add_argument("--slot", default="a")
    s.add_argument("--branch")
    s.add_argument("--cores", type=int, default=6)
    s.add_argument("--ram-gb", type=int, default=12)
    s.add_argument("--placement", default="parked")
    s.add_argument("--json", action="store_true")
    s.set_defaults(fn=remote_setup)
    s = rsub.add_parser("apply")
    s.add_argument("--slot", default="a")
    s.add_argument("--sha")
    s.add_argument("--fetch")
    s.add_argument("--want-sha")
    s.add_argument("--branch")
    s.add_argument("--rebuild", action="store_true")
    s.add_argument("--background", action="store_true")
    s.add_argument("--json", action="store_true")
    s.set_defaults(fn=remote_apply)
    s = rsub.add_parser("status")
    s.add_argument("--json", action="store_true")
    s.add_argument("--fast", action="store_true")
    s.set_defaults(fn=remote_status)
    for name, fn in (("health", remote_health), ("release", remote_release)):
        s = rsub.add_parser(name)
        s.add_argument("--slot", default="a")
        s.add_argument("--json", action="store_true")
        s.set_defaults(fn=fn)

    args = ap.parse_args()
    return args.fn(args)


if __name__ == "__main__":
    sys.exit(main())
