#!/usr/bin/env python3
"""One cmux-next-ios-sim.sh step, on a warm ios-live slot first, the fleet only when no slot can run it.

A drop-in for `cmux-ci run --class simulator --script scripts/ci/cmux-next-ios-sim.sh ARGS`:

    scripts/ci/ios-sim-run --ref SHA --arg test --arg only=... --arg ui=... --arg video --artifact OUT.zip

Leo, 2026-11-29: "we need the end to end to end loop for ios to be better somehow ... you said 16 seconds so why
wasn'i that kind of stuff getting served evrey 16 seconds", then "ios takes priority on ios and they shouldn't
really do much else". The fleet `simulator` queue waited p50 752 min (test) / 441 min (shots) before cmux#66380
(hq docs/findings/2026-11-25-ios-devloop-no-build.md), while the ios-live slots sat warm. So a step a slot takes
(MODE test, shots or build, no pinned host, no sign-in, no device app) runs as `ios-live test` on a slot of its
own, and its evidence.zip lands at --artifact; anything else, no free slot, slot tooling that failed before the
step ran, or a slot step that ended with no verdict (SLOT_NO_VERDICT: a full disk on the slot's host, a kill), goes to
`cmux-ci run` with the same arguments. The step's verdict is the exit code either way.

--via (or CMUX_IOS_SIM_VIA): auto (default) = slot, then fleet; slot = slot only (exit 75 when none); fleet = fleet.

A --ref that is a commit id is resolved to its full SHA here before either route: a slot fetches only a full SHA from
GitHub, so a short one ended with no result (msb-ios-metal, 2026-12-22). The step's SUMMARY.md names the commit it
checked out (`- commit:`) and the commit its app was built from (`- app commit:`, Info.plist CmuxMobileSourceCommit);
either one naming another commit than the one asked for refuses the result (exit 65), whichever route ran it.
"""

from __future__ import annotations

import argparse
import os
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))  # The gesture workflow invokes this script with python3 -I.
from ci_process_tree import run_bounded  # noqa: E402

REPO_ROOT = HERE.parents[1]
DEFAULT_SLOT_TIMEOUT_SECONDS = 7200
SIM_SCRIPT = "scripts/ci/cmux-next-ios-sim.sh"
IOS_LIVE = REPO_ROOT / "scripts" / "ios-live" / "ios-live"
SLOT_MODES = ("test", "shots", "build")
# Arguments that need something a slot does not have: a device app (try=, handoff=), the person's own iPhone.
SLOT_REFUSED_ARGS = re.compile(r"^(try|handoff)=")
# Fleet-only flags: a pinned host or a sealed sign-in session is the fleet's to give.
FLEET_ONLY_FLAGS = ("--target-worker", "--sign-in", "--label")
SLOT_DONE = re.compile(r"^ios-live: test (\S+) exit (\d+); waited (\S+) s for the slot, ran (\S+) s; .*evidence: (\S+)$", re.M)
NO_SLOT_EXIT = 75  # EX_TEMPFAIL: --via slot and no slot ran it
WRONG_BUILD_EXIT = 65  # EX_DATAERR: the evidence is of another commit than --ref
HEX_REF = re.compile(r"^[0-9a-f]{4,40}$")
SUMMARY_COMMIT = re.compile(r"^- commit: ([0-9a-f]{40})\s*$", re.M)
SUMMARY_APP_COMMIT = re.compile(r"^- app commit: (\S+)\s*$", re.M)
# A slot step's exits that are no verdict on the change, as the build-fleet controller reads a simulator step's
# (sim_stop_on_red.go simNoVerdictExits; scripts/ci/ios_verify.py SLOT_NO_VERDICT): 69 and 75 the script's own (75:
# SwiftPM never resolved, or a full disk, scripts/ci/ios_sim_enospc.py), 124 a timeout, 137 and 143 a kill. Such a
# step was the slot host's, not the change's: it runs again on the fleet (auto), or ends as no slot ran it (--via slot).
SLOT_NO_VERDICT = {69, 75, 124, 137, 143}


def via_mode(arg: str | None, environ=os.environ) -> str:
    v = (arg or environ.get("CMUX_IOS_SIM_VIA") or "auto").strip()
    return v if v in ("auto", "slot", "fleet") else "auto"


def parse(argv: list[str]) -> tuple[argparse.Namespace, list[str]]:
    """Our own flags, and the cmux-ci run flags (passed to the fleet untouched)."""
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0], add_help=True)
    p.add_argument("--via", default=None)
    p.add_argument("--client", default=os.environ.get("CMUX_CI_CLIENT") or shutil.which("cmux-ci") or "cmux-ci")
    p.add_argument("--lease-min", type=int, default=120)
    ours, rest = p.parse_known_args(argv)
    if rest[:1] == ["run"]:
        rest = rest[1:]
    return ours, rest


def fleet_view(rest: list[str]) -> dict:
    """What a slot needs from the cmux-ci run flags: the ref, the step's words, the artifact path, and why not."""
    ref, words, artifact, why = None, [], None, []
    script = SIM_SCRIPT
    timeout = DEFAULT_SLOT_TIMEOUT_SECONDS
    i = 0
    while i < len(rest):
        a = rest[i]
        key, eq, val = a.partition("=")
        has_val = bool(eq)
        nxt = rest[i + 1] if i + 1 < len(rest) else None
        take = (lambda: (val if has_val else nxt))
        step = 1 if has_val else 2
        if key == "--ref":
            ref = take()
        elif key == "--arg":
            words.append(take())
        elif key == "--artifact":
            artifact = take()
        elif key == "--script":
            script = take()
        elif key == "--timeout":
            try:
                seconds = int(take() or "")
                timeout = seconds if seconds > 0 else DEFAULT_SLOT_TIMEOUT_SECONDS
            except ValueError:
                why.append("invalid --timeout")
        elif key == "--class":
            if take() != "simulator":
                why.append(f"class {take()}")
        elif key in FLEET_ONLY_FLAGS:
            why.append(key)
            step = 1 if has_val or not nxt or nxt.startswith("--") else 2
        else:
            # A flag of cmux-ci run's own (--key, --timeout, --urgent, --no-supersede, ...): the fleet's business.
            step = 1 if has_val or not nxt or nxt.startswith("--") else 2
        i += step
    if script != SIM_SCRIPT:
        why.append(f"script {script}")
    if not ref:
        why.append("no --ref")
    if not words or words[0] not in SLOT_MODES:
        why.append(f"mode {words[0] if words else 'none'} (a slot runs {', '.join(SLOT_MODES)})")
    why += [w for w in words if SLOT_REFUSED_ARGS.match(w)]
    return {"ref": ref, "words": words, "artifact": artifact, "timeout": timeout, "why": why}


def say(msg: str) -> None:
    print(f"ios-sim-run: {msg}", file=sys.stderr, flush=True)


def resolve_ref(ref: str | None, run=subprocess.run) -> str | None:
    """A commit id as its full SHA (from this checkout); any other ref (a branch) as given. Raises ValueError when a
    commit id names no commit here."""
    if not ref or not HEX_REF.match(ref):
        return ref
    # No lazy fetch: in a partial clone a missing commit id would wait on the network instead of failing.
    out = run(["git", "rev-parse", "-q", "--verify", f"{ref}^{{commit}}"], cwd=REPO_ROOT, capture_output=True, text=True,
              env={**os.environ, "GIT_NO_LAZY_FETCH": "1"})
    full = out.stdout.strip()
    if out.returncode or not re.fullmatch(r"[0-9a-f]{40}", full):
        raise ValueError(f"--ref {ref} names no commit in this checkout (git fetch it, then pass it again)")
    return full


def with_ref(rest: list[str], full: str) -> list[str]:
    """The cmux-ci run flags with --ref set to `full`."""
    out, i = [], 0
    while i < len(rest):
        a = rest[i]
        if a == "--ref" and i + 1 < len(rest):
            out += ["--ref", full]
            i += 2
            continue
        out.append(f"--ref={full}" if a.startswith("--ref=") else a)
        i += 1
    return out


def wrong_build(evidence: Path, sha: str | None) -> str | None:
    """Why the step's evidence is not of `sha` (a full SHA), or None. No evidence, or a ref that is not a commit id,
    is not judged here."""
    import zipfile
    if not sha or not re.fullmatch(r"[0-9a-f]{40}", sha) or not evidence.is_file():
        return None
    try:
        with zipfile.ZipFile(evidence) as z:
            summary = z.read("SUMMARY.md").decode("utf-8", "replace")
    except (OSError, KeyError, zipfile.BadZipFile):
        return None
    commit = SUMMARY_COMMIT.search(summary)
    if commit and commit.group(1) != sha:
        return f"the step checked out {commit.group(1)}, not {sha}"
    app = SUMMARY_APP_COMMIT.search(summary)
    if app and re.fullmatch(r"[0-9a-f]{40}", app.group(1)) and app.group(1) != sha:
        return f"the step's app was built from {app.group(1)}, not {sha}"
    return None


def slot_run(view: dict, lease_min: int, environ=os.environ) -> int | None:
    """The step on an ios-live slot: its exit code, or None when no slot ran it (the caller then sends it on)."""
    if not IOS_LIVE.is_file():
        say("no scripts/ios-live/ios-live in this checkout")
        return None
    env = dict(environ)
    env.setdefault("IOS_LIVE_OWNER", f"ios-sim-run/{os.uname().nodename}/{os.getpid()}")
    try:
        take = subprocess.run([str(IOS_LIVE), "lease", "take", str(max(1, min(lease_min, 120)))], cwd=REPO_ROOT,
                              env=env, capture_output=True, text=True, timeout=600)
    except (OSError, subprocess.TimeoutExpired) as e:
        say(f"no ios-live slot ({e})")
        return None
    if take.returncode:
        say(f"no free ios-live slot ({take.stderr.strip()[-200:]})")
        return None
    say(f"slot {take.stdout.strip().splitlines()[-1] if take.stdout.strip() else '?'}: "
        f"cmux-next-ios-sim.sh {' '.join(view['words'])} at {view['ref'][:12]}")
    try:
        proc = run_bounded([str(IOS_LIVE), "test", "--ref", view["ref"], *view["words"]], cwd=REPO_ROOT, env=env,
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                           errors="replace", timeout=view["timeout"])
    except subprocess.TimeoutExpired as error:
        if error.output:
            print(error.output, end="", flush=True)
        say(f"the slot wait exceeded {view['timeout']} s")
        return None
    except OSError as error:
        say(f"could not start the slot test ({error})")
        return None
    finally:
        try:
            drop = run_bounded([str(IOS_LIVE), "lease", "drop"], cwd=REPO_ROOT, env=env,
                               capture_output=True, text=True, timeout=300)
            if drop.returncode:
                say(f"could not drop the slot lease ({drop.stderr.strip()[-200:]})")
        except (OSError, subprocess.TimeoutExpired) as error:
            say(f"could not drop the slot lease ({error})")
    print(proc.stdout, end="", flush=True)
    done = SLOT_DONE.search(proc.stdout)
    if not done:
        say(f"the slot gave no result (exit {proc.returncode})")
        return None
    rc = int(done.group(2))
    if rc in SLOT_NO_VERDICT:
        say(f"the slot's step gave no verdict (exit {rc}: a host fault such as a full disk; run {done.group(1)}, "
            f"evidence {done.group(5)})")
        return None
    evidence = REPO_ROOT / done.group(5) / "evidence.zip"
    if view["artifact"]:
        dest = Path(view["artifact"])
        if evidence.is_file():
            dest.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(evidence, dest)
            say(f"evidence: {dest}")
        else:
            say(f"the slot run left no evidence.zip ({evidence})")
    say(f"route ios-live slot, run {done.group(1)}, exit {rc}, waited {done.group(3)} s, ran {done.group(4)} s")
    why = wrong_build(evidence, view["ref"])
    if why:
        say(f"refused: {why} (evidence {done.group(5)})")
        return WRONG_BUILD_EXIT
    return rc


def fleet_run(client: str, rest: list[str]) -> int:
    argv = [client, "run"]
    if "--class" not in rest and not any(a.startswith("--class=") for a in rest):
        argv += ["--class", "simulator"]
    if "--script" not in rest and not any(a.startswith("--script=") for a in rest):
        argv += ["--script", SIM_SCRIPT]
    say("route fleet: " + " ".join(argv[1:] + rest))
    return subprocess.call(argv + rest)


def main(argv: list[str] | None = None) -> int:
    ours, rest = parse(sys.argv[1:] if argv is None else argv)
    via = via_mode(ours.via)
    try:
        full = resolve_ref(fleet_view(rest)["ref"])
    except ValueError as error:
        say(str(error))
        return 2
    if full:
        rest = with_ref(rest, full)
    view = fleet_view(rest)
    if via != "fleet":
        if view["why"]:
            say(f"the fleet runs it: {'; '.join(view['why'])}")
            if via == "slot":
                return NO_SLOT_EXIT
        else:
            t0 = time.monotonic()
            rc = slot_run(view, ours.lease_min)
            if rc is not None:
                return rc
            if via == "slot":
                return NO_SLOT_EXIT
            say(f"falling back to the fleet after {time.monotonic() - t0:.0f} s")
    rc = fleet_run(ours.client, rest)
    why = wrong_build(Path(view["artifact"]), view["ref"]) if view["artifact"] else None
    if why:
        say(f"refused: {why} (evidence {view['artifact']})")
        return WRONG_BUILD_EXIT
    return rc


if __name__ == "__main__":
    sys.exit(main())
