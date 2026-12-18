#!/usr/bin/env python3
"""The one list of CI failures the machine or a service caused, not the change: what a step may run once more.

Goal ci-false-reds-under-half-pct: "Under 0.5% of failed CI job attempts on cmux turn green on rerun." The rolling 24 h
to 2026-11-30 12Z had 182 such false reds over about 70 signatures, most with five or fewer each, so fixing them one
signature at a time never ends. A failure whose output says the network, GitHub's API, the runner's memory, disk or
setup failed is retried inside the job instead, so the attempt never goes red:

  - `ci/run` (scripts/ci/ci_steps.py) runs a blocking step that exited non-zero with an INFRA match (and no CODE
    match) once more, alone, after the job's other steps, beside its contended-timeout retry, under one cap;
  - a raw workflow step opts in with `shell: python3 scripts/ci/infra_failure.py shell {0}`: the step's script runs
    under `bash -eo pipefail`, as GitHub's own bash shell would, and once more after an INFRA failure.

Each retry prints `::warning title=Infra retry::<pattern>`, so how often each pattern fires stays measured.

A real failure is never retried: CODE patterns (a compile error, a failed test, a panic, a lint) veto any INFRA match in
the same output, and a step that ran past its timeout is not this file's (ci_steps.contended_retries owns that).

  infra_failure.py classify [FILE]    the first INFRA pattern FILE (stdin) matches and `retry`/`no-retry`; exit 1: none
  infra_failure.py shell SCRIPT       run SCRIPT as bash; once more after an infra failure (a workflow step's shell)

Patterns come from the false-red ledger (hq build-fleet/data/ci_per_pr.py --false-red-rows) and from the machine
signatures classify_failures.py already kept (runner-lost, disk-full, runner-hook-refused); that file reads its
copies from here. tests/test_ci_infra_failure.py holds each pattern to a ledger line and each veto to a real failure.
"""

from __future__ import annotations

import os
import re
import subprocess
import sys
import time
from dataclasses import dataclass


@dataclass(frozen=True)
class Pattern:
    name: str
    regex: re.Pattern[str]
    why: str
    # Whether a second try in the same job, seconds later, can pass. False: an infra failure all the same (counted,
    # and never called the change's), but one a retry here repeats (a rate limit whose reset is an hour off, a runner
    # image without the tool): its fix is elsewhere (the quota, the runner pool).
    retry: bool = True


def pattern(name: str, regex: str, why: str, retry: bool = True) -> Pattern:
    return Pattern(name, re.compile(regex, re.MULTILINE), why, retry)


# Shared with classify_failures.py's machine signatures (it imports these strings).
RUNNER_LOST = (r"lost communication with the server|The runner has received a shutdown signal"
               r"|The hosted runner encountered an error")
DISK_FULL = r"No space left on device"
RUNNER_HOOK_REFUSED = r"(?:cmux-runner-hook|glaeda-cmux-runner-hook): refused: "
# Shared with base_red_excuse.py's setup_tool_missing (it imports this string), not an INFRA retry: a tool-setup
# action (`uses: oven-sh/setup-bun@...`) that restored its tool cache and then found no tool there, in @actions/io's
# words. hq#47615's 'Tooling tests' (run 47044793725, job 144042801745, elastic runner w12, 2026-12-02): `Set up Bun`
# printed `##[error]Error: Unable to locate executable file: /home/runner/.bun/bin/bun. ...` and a re-run passed. An
# action step never runs under ci/run or `infra_failure.py shell`, and a `run:` step printing it is the repo's own
# code: the classifier reads it only from a failed external action's section.
SETUP_TOOL_MISSING = r"Unable to locate executable file: "

# First match names the retry. Each cites the false reds (rolling 24 h to 2026-11-30 12Z) it was written from.
INFRA = (
    # Jobs 141621704216, 141592943938, 141556230862 (7): the job dies with the runner; a step sees this rarely.
    # Not retried: the job dies with the runner, and a full disk or a refusing hook is the runner pool's to fix.
    pattern("runner-lost", RUNNER_LOST, "the runner went away mid-job", retry=False),
    pattern("disk-full", DISK_FULL, "the runner's disk is full", retry=False),
    pattern("runner-hook-refused", RUNNER_HOOK_REFUSED, "the owned runner refused the job (busy or out of disk)",
            retry=False),
    # cmux-tui-clippy-changed.py's own words for a SIGKILLed rustc (24 false reds), a shell's `Killed` line and
    # cargo's `(signal: 9, SIGKILL...)`.
    pattern("oom-kill",
            r"the compiler was killed \(SIGKILL\)|the runner ran out of memory|signal: 9, SIGKILL"
            r"|^(?:\S+: )?(?:line \d+: )?\d+ Killed\s|Out of memory: Killed process|fatal runtime error: out of memory",
            "a process was killed for memory"),
    # GitHub's API quota and its transient errors.
    pattern("github-rate-limit",
            r"API rate limit exceeded|secondary rate limit|rate-limited until \d|GitHub's API budget refused"
            r"|You have exceeded a secondary rate limit",
            "GitHub's API quota ran out", retry=False),
    pattern("github-5xx",
            r"HTTP (?:500|502|503|504)\b|HTTP/[\d.]+ (?:500|502|503|504)\b|(?:500|502|503|504) (?:Internal Server Error"
            r"|Bad Gateway|Service Unavailable|Gateway Time-?out)|Server Error: (?:500|502|503|504)"
            r"|returned error: (?:500|502|503|504)",
            "a service answered 5xx"),
    pattern("github-integration-refused", r"Resource not accessible by integration",
            "the job's installation token was refused (another installation's token works on a rerun)", retry=False),
    # Network: name lookup, connect, reset, TLS, a fetch cut short. git_fetch_retry.py retries these per call; here
    # they are caught where a call has no retry of its own.
    pattern("network",
            r"Could not resolve host|Temporary failure in name resolution|Name or service not known"
            r"|Connection (?:reset by peer|refused|timed out)|Failed to connect to \S+ port \d+|Operation timed out"
            r"|Operation too slow|SSL_ERROR_SYSCALL|SSL_connect|gnutls_handshake\(\) failed|TLS handshake timeout"
            r"|early EOF|unexpected disconnect while reading sideband|the remote end hung up unexpectedly"
            r"|RPC failed; (?:HTTP \d+ )?curl \d+|curl: \((?:6|7|18|28|35|52|56|92)\) |ETIMEDOUT|ECONNRESET|EAI_AGAIN"
            r"|ECONNREFUSED|socket hang up|getaddrinfo \w+|Failed to clone repository https?://"
            r"|unable to resolve requested revision \(HTTPError\)|urlopen error|RemoteDisconnected|IncompleteRead"
            r"|TimeoutError: \[Errno 110\]|net/http: request canceled|i/o timeout|dial tcp \S+: connect:",
            "the network failed"),
    # A package or tool cache another job holds or half-wrote (EIO copying bun's cache, job 141... gallery measure).
    pattern("cache-io", r"EIO: failed copying files from cache|ENOENT: failed copying files from cache"
            r"|Text file busy", "a shared cache was busy or half-written"),
    # A git lock or index another process (or a killed one) left on a reused workspace.
    pattern("git-lock", r"Unable to create '[^']*\.lock': File exists|fatal: unable to write new index file"
            r"|another git process seems to be running", "a git lock was left on the workspace"),
    # Runner setup: a machine without what the job needs right now.
    pattern("runner-setup",
            r"no available iOS \d+ iPhone simulator on this runner|cannot reach docker"
            r"|Unable to boot (?:the )?Simulator|CoreSimulatorService connection (?:became invalid|interrupted)"
            r"|The version '[\d.]+' with architecture '\w+' was not found",
            "the runner lacked a simulator, docker or tool it normally has", retry=False),
    # The build fleet's reader answered "down" (not "none": none can be a real no-build).
    pattern("fleet-unreachable", r"reader said down|the build controller (?:is unreachable|did not answer)",
            "the build fleet's controller did not answer"),
)

# A real failure in the same output: never retried, whatever infra line it also printed.
CODE = (
    # A rustc or clippy diagnostic with its location (`error[E0425]: ...` then `  --> src/x.rs:1:2`); cargo's own
    # `error: could not compile` after a SIGKILL has no location.
    pattern("rust-error", r"^error(?:\[[\w:]+\])?: .*\n\s*--> \S+:\d+:\d+|^error: aborting due to", ""),
    pattern("compile-error", r"\S+\.(?:swift|m|mm|c|h|cc|cpp|ts|tsx|js|mjs|py|rs|zig|go):\d+:\d+: error: ", ""),
    pattern("swift-test", r"^✘ (?:Test|Suite) .+ (?:recorded an issue|failed after)|\.swift:\d+: error: -\[", ""),
    pattern("simulator-test", r"^iOS simulator test cases: Failed [1-9]\d*,"
            r"|^FAILED: CmuxMobileKit-Package / \S+ / \S+ / \S+", ""),
    pattern("rust-test", r"^test .+ \.\.\. FAILED$|^failures:$|panicked at ", ""),
    pattern("python-test", r"^(?:FAIL|ERROR): test\w* \(|^AssertionError|^FAILED \S+::", ""),
    pattern("js-test", r"^\(fail\) |^ FAIL |✗ .+ failed|Tests? Files? +\d+ failed|AssertionError", ""),
    pattern("guard", r"^\s*FAIL\s+[\d.]+s\s|^LAB-FAIL |^RATCHET_NEW_FAILURE ", ""),
    pattern("clippy", r"clippy found compile errors|^warning: .* generated \d+ warnings?.*\n.*-D warnings", ""),
)


def classify(text: str) -> Pattern | None:
    """The first INFRA pattern TEXT matches, unless a CODE pattern matches too (then None: a real failure).
    A caller retries only when the pattern's `retry` is true (retryable)."""
    if any(p.regex.search(text) for p in CODE):
        return None
    return next((p for p in INFRA if p.regex.search(text)), None)


def retryable(text: str) -> Pattern | None:
    """classify's pattern when a second try can pass, else None."""
    p = classify(text)
    return p if p is not None and p.retry else None


def warning(name: str, what: str, p: Pattern, outcome: str) -> str:
    return (f"::warning title=Infra retry::{what} {name} failed on infra pattern `{p.name}` ({p.why}); "
            f"{outcome} (scripts/ci/infra_failure.py)")


RETRY_PAUSE_S = 15


def shell(script: str, pause: float = RETRY_PAUSE_S, out=sys.stdout) -> int:
    """Run SCRIPT under `bash --noprofile --norc -eo pipefail` (GitHub's bash shell); once more after an INFRA
    failure. Output streams through as it comes, and is kept to classify."""
    step = os.environ.get("GITHUB_STEP_NAME") or os.environ.get("GITHUB_ACTION") or os.path.basename(script)
    code, text = _run(script, out)
    if code == 0:
        return 0
    p = retryable(text)
    if p is None:
        return code
    print(warning(step, "step", p, f"running it once more in {pause:.0f} s"), file=out, flush=True)
    time.sleep(pause)
    code, _ = _run(script, out)
    print(warning(step, "step", p, "it passed on the second try" if code == 0 else f"it failed again (exit {code})"),
          file=out, flush=True)
    return code


def _run(script: str, out) -> tuple[int, str]:
    proc = subprocess.Popen(["bash", "--noprofile", "--norc", "-eo", "pipefail", script],
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace", start_new_session=True)
    kept: list[str] = []
    assert proc.stdout is not None
    for line in proc.stdout:
        out.write(line)
        out.flush()
        kept.append(line)
    proc.stdout.close()
    return proc.wait(), "".join(kept)


def main(argv: list[str] | None = None) -> int:
    args = sys.argv[1:] if argv is None else argv
    if args[:1] == ["classify"] and len(args) <= 2:
        text = open(args[1], encoding="utf-8", errors="replace").read() if len(args) == 2 else sys.stdin.read()
        p = classify(text)
        if p is None:
            return 1
        print(f"{p.name} {'retry' if p.retry else 'no-retry'}")
        return 0
    if args[:1] == ["shell"] and len(args) == 2:
        return shell(args[1])
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main())
