#!/usr/bin/env python3
"""Run CMUX's fast CI static checks locally, before a native build or push."""
import argparse
from concurrent.futures import ThreadPoolExecutor, as_completed
import fnmatch
import hashlib
import json
import math
import os
from pathlib import Path
import platform
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time

# Discovery must not create new inputs in an otherwise clean checkout.
sys.dont_write_bytecode = True
import verification_receipt as receipt

# These are the production checks from CI's static-preflight job. Keep command
# ownership in the existing scripts; local and CI use this one recipe list.
CHECKS = (
    ("xcstrings", "static_analysis", "XCStrings structure", ["python3", "scripts/lint-xcstrings.py"]),
    ("localization", "static_analysis", "Localization parity", ["python3", "scripts/localization_catalog.py", "check"]),
    ("localization-defaults", "static_analysis", "Swift defaultValue parity", ["python3", "scripts/localization_defaults.py"]),
    ("project-tests", "tests", "Project normalizer tests", ["python3", "tests/test_normalize_pbxproj.py"]),
    ("project", "static_analysis", "Xcode project normalization and version", ["bash", "scripts/check-pbxproj.sh"]),
    ("launch-policy", "static_analysis", "Generated Claude launch policy", ["python3", "scripts/generate-claude-launch-environment-policy.py", "--check"]),
    ("test-wiring", "static_analysis", "Swift test wiring and regression guard", ["bash", "tests/test_ci_pbxproj_test_wiring.sh"]),
    ("package-groups", "static_analysis", "Workspace Swift package groups", ["python3", "scripts/check-workspace-package-groups.py", "--check"]),
    ("feature-flags", "static_analysis", "Feature flag policy", ["python3", "scripts/lint-feature-flags.py"]),
    ("backend-migrations", "static_analysis", "cmux-next backend migrations only through a PR",
     ["python3", "scripts/check-backend-migration-flow.py"]),
    ("cloud-handlers-tests", "tests", "Cloud action handler check tests", ["python3", "tests/test_check_cloud_action_handlers.py"]),
    ("cloud-handlers", "static_analysis", "Every Cloud action has a handler",
     ["python3", "scripts/cmux-next/check-cloud-action-handlers.py"]),
)


# Additional inputs read by each existing recipe. Its command script is included
# automatically below. Patterns are repository-relative fnmatch patterns.
# Unknown files select the full recipe; this is not a general dependency graph.
CHECK_INPUTS = {
    "xcstrings": ("*.xcstrings",),
    "localization": ("*.xcstrings", "scripts/localization-allowed-omissions.json",
                     "scripts/localization-plurals.json"),
    "localization-defaults": ("*.xcstrings", "Sources/*", "Packages/*", "CLI/*", "ios/*", "TunnelExtension/*",
                              "scripts/localization_catalog.py", "scripts/localize_changes.py",
                              "scripts/localization-default-mismatches.json"),
    "project-tests": ("scripts/normalize-pbxproj.py", "scripts/check-pbxproj-group-membership.py"),
    "project": ("scripts/normalize-pbxproj.py", "scripts/check-pbxproj-group-membership.py",
                "cmux.xcodeproj/project.pbxproj",
                ".xcode-version"),
    "launch-policy": (
        "scripts/claude-launch-environment-policy.json",
        "agent-chat/adapters/claude-environment-policy.generated.ts"),
    "test-wiring": ("scripts/lint-pbxproj-test-wiring.sh",),
    "package-groups": ("Packages/*", "cmux.xcworkspace/contents.xcworkspacedata"),
    "feature-flags": ("web/*", "Packages/*", "ios/*",
                      "scripts/retired-feature-flags.txt"),
    "backend-migrations": ("backend/db/migrations/*",),
    "cloud-handlers-tests": ("scripts/cmux-next/check-cloud-action-handlers.py",),
    "cloud-handlers": ("plans/cmux-next/action-catalog.json", "plans/cmux-next/cloud-actions-without-handler.txt",
                       "Packages/macOS/CmuxNext/Sources/*"),
}


INTEGRATION_BRANCH = "feat-cmux-next"


def automatic_scope(repo, environ):
    """Use local Git metadata only; CI keeps the full static recipe."""
    if any(environ.get(key, "").lower() not in ("", "0", "false", "no")
           for key in ("CI", "GITHUB_ACTIONS")):
        return {"mode": "ci_full", "base_ref": None, "reason": "CI: full static recipe"}
    candidates = []
    for remote in ("upstream", "origin"):
        try:
            base = subprocess.run(
                ["git", "-C", str(repo), "symbolic-ref", "-q", f"refs/remotes/{remote}/HEAD"],
                capture_output=True, text=True, check=True, timeout=5).stdout.strip()
        except (OSError, subprocess.SubprocessError):
            continue
        candidates.append((base, f"Local default-branch reference: {base} (no fetch)"))
    # feat-cmux-next split from main long ago, so main's merge base with one of its branches is that
    # old split and would select every check. The candidate with the fewest commits between it and
    # HEAD wins; ties keep list order. On a large partial clone each git call takes seconds.
    ranked = []
    for remote in ("upstream", "origin"):
        base = f"refs/remotes/{remote}/{INTEGRATION_BRANCH}"
        candidates.append((base, f"Local integration-branch reference: {base} (no fetch)"))
    for order, (base, reason) in enumerate(candidates):
        try:
            ahead = int(subprocess.run(["git", "-C", str(repo), "rev-list", "--count", f"{base}..HEAD"],
                                       capture_output=True, text=True, check=True, timeout=30).stdout)
        except (OSError, ValueError, subprocess.SubprocessError):
            continue
        ranked.append((ahead, order, base, reason))
    # rev-list counts every HEAD commit for a base with no shared history, so confirm the winner's
    # merge base, falling back to the next candidate.
    for _, _, base, reason in sorted(ranked):
        try:
            subprocess.run(["git", "-C", str(repo), "merge-base", base, "HEAD"],
                           capture_output=True, check=True, timeout=30)
        except (OSError, subprocess.SubprocessError):
            continue
        return {"mode": "affected", "base_ref": base, "reason": reason}
    return {"mode": "full_fallback", "base_ref": None,
            "reason": "No usable local base reference: full static recipe; parse local Swift edits"}


def affected_checks(repo, base, *, discovery=None):
    if discovery is None:
        paths, evidence = changed_files(repo, base, include_deleted=True)
    else:
        paths, _, observed = discovery
        evidence = dict(observed)
    reasons = {item[0]: [] for item in CHECKS}
    # This lint checks review dates against today's date, not just file contents.
    reasons["feature-flags"].append("time_sensitive")
    unknown = []
    for path in paths:
        matched = False
        for name, _, _, argv in CHECKS:
            if any(fnmatch.fnmatchcase(path, pattern)
                   for pattern in (argv[1],) + CHECK_INPUTS[name]):
                reasons[name].append(path)
                matched = True
        prose = (path in ("README.md", "CONTRIBUTING.md", "CLAUDE.md", "AGENTS.md", "STYLE.md",
                          "CODE_OF_CONDUCT.md", "SECURITY.md")
                 or (path.endswith(".md") and path.startswith(("docs/", "skills/"))))
        if not matched and not prose:
            unknown.append(path)
    if unknown:
        for values in reasons.values():
            values.append("unknown_input_fallback")
    selected = [name for name, _, _, _ in CHECKS if reasons[name]]
    evidence.update(paths=paths, reasons={name: reasons[name] for name in selected},
                    omitted={name: {"status": "skipped", "executed": False,
                                   "reason": "no_changed_declared_input"}
                             for name in reasons if name not in selected},
                    fallback_paths=unknown, scope="existing fast static recipe only")
    return selected, evidence


def affected_inputs(repo, paths):
    result = []
    for name in paths:
        path = repo / name
        state, value = "file", None
        try:
            value = receipt.digest(path.read_bytes())
        except FileNotFoundError:
            state = "absent"
        except IsADirectoryError:
            state = "directory"
        except OSError:
            state = "unreadable"
        result.append({"path": name, "sha256": value, "state": state})
    return result


def explain_affected(evidence, stream):
    print(f'Affected selection: {len(evidence["reasons"])}/{len(CHECKS)} checks; '
          f'{len(evidence["paths"])} changed paths.', file=stream)
    for name, reasons in evidence["reasons"].items():
        # repr keeps filenames with newlines from becoming terminal control text.
        print(f"  {name}: " + ", ".join(repr(reason) for reason in reasons), file=stream)
    if evidence.get("fallback_paths"):
        # Name the paths no check declares, so the full-recipe fallback says what caused it.
        print("  unknown inputs: " + ", ".join(repr(path) for path in evidence["fallback_paths"]), file=stream)


def stop_process(proc):
    """Settle our process group before observing source or reporting interruption."""
    try:
        os.killpg(proc.pid, signal.SIGTERM)
    except ProcessLookupError:
        pass
    try:
        proc.wait(timeout=2)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        proc.wait()


_ACTIVE_PROCESSES = set()
_ACTIVE_PROCESSES_LOCK = threading.Lock()
_CANCEL_REQUESTED = threading.Event()


def stop_active_processes():
    """Settle every concurrently running check after an interrupt."""
    with _ACTIVE_PROCESSES_LOCK:
        active = tuple(_ACTIVE_PROCESSES)
    for proc in active:
        stop_process(proc)


def execute(repo, item, timeout):
    name, phase, label, argv = item
    started = time.monotonic()
    result = {"id": name, "phase": phase, "label": label, "argv": argv,
              "status": "unsupported", "executed": False, "exit_code": None,
              "output_sha256": None, "tests": None, "cancelled": False}
    script = repo / argv[1]
    result["script_sha256"] = receipt.digest(script.read_bytes()) if script.is_file() else None
    # Child output never fills a pipe or the public receipt. Retain a bounded
    # diagnostic tail for this local invocation; the temporary raw log is removed.
    with tempfile.TemporaryFile() as log:
        proc = None
        try:
            with _ACTIVE_PROCESSES_LOCK:
                # Cancellation sets the event before taking this lock. A
                # worker that has not started yet therefore cannot cross
                # Popen after the cancellation snapshot.
                if _CANCEL_REQUESTED.is_set():
                    result["status"] = "interrupted"
                    result["cancelled"] = True
                    output = "Interrupted before this check started."
                else:
                    proc = subprocess.Popen(argv, cwd=repo, stdout=log, stderr=subprocess.STDOUT,
                                            start_new_session=True)
                    _ACTIVE_PROCESSES.add(proc)
            if proc is None:
                result["elapsed_seconds"] = round(time.monotonic() - started, 3)
                return result, output
            result["executed"] = True
            try:
                code = proc.wait(timeout=timeout)
                result["status"] = "passed" if code == 0 else "failed"
                if code < 0 or code in (130, 143):
                    result["status"] = "interrupted"
                if _CANCEL_REQUESTED.is_set():
                    result["status"] = "interrupted"
                    result["cancelled"] = True
                result["exit_code"] = code
            except (subprocess.TimeoutExpired, KeyboardInterrupt) as error:
                stop_process(proc)
                result["status"] = "interrupted"
                result["exit_code"] = proc.returncode
                result["cancelled"] = isinstance(error, KeyboardInterrupt)
            log.seek(0)
            hashed = hashlib.sha256()
            tail = b""
            for chunk in iter(lambda: log.read(65536), b""):
                hashed.update(chunk)
                tail = (tail + chunk)[-8192:]
            result["output_sha256"] = hashed.hexdigest()
            output = tail.decode("utf-8", errors="replace")
            if phase == "tests":
                counts, ok = receipt.unittest_summary(output)
                result["tests"] = counts
                if result["status"] == "passed" and not (ok and (counts["executed"] or 0) > 0):
                    result["status"] = "failed"
                    output += "\nNo usable nonzero unittest execution summary; tests claim failed.\n"
        except OSError as error:
            output = str(error)
        finally:
            if proc is not None:
                with _ACTIVE_PROCESSES_LOCK:
                    _ACTIVE_PROCESSES.discard(proc)
    result["elapsed_seconds"] = round(time.monotonic() - started, 3)
    return result, output


def swift_paths(repo, names):
    paths = []
    for name in names:
        path = (repo / name).resolve()
        if not path.is_relative_to(repo.resolve()) or not path.is_file() or path.suffix != ".swift":
            raise ValueError(f"--swift requires an existing .swift file inside the checkout: {name}")
        if path not in paths:
            paths.append(path)
    return paths


def observe_swift_inputs(repo, paths):
    inputs = []
    for path in paths:
        try:
            digest = receipt.digest(path.read_bytes())
        except OSError:
            digest = None
        inputs.append({"path": str(path.relative_to(repo.resolve())), "sha256": digest})
    return inputs


def discover_changed_paths(repo, base, include_deleted=False):
    """Observe changed inputs and Swift parse candidates in one Git discovery."""
    def git(*args):
        return subprocess.run(["git", "-C", str(repo), *args], capture_output=True,
                              check=True, timeout=15).stdout
    try:
        base_sha = git("rev-parse", "--verify", "--end-of-options", f"{base}^{{commit}}").decode().strip()
        merge_base = git("merge-base", base_sha, "HEAD").decode().strip()
        changed = git("diff", "--name-status", "-z", "--diff-filter=ACDMRTUXB",
                      "--no-renames", merge_base, "--")
        # Managed native caches may predate the checkout's ignore rules. Do not
        # select generated test runners there as contributor source edits.
        untracked = git("ls-files", "--others", "--exclude-standard", "-z", "--",
                        ".", ":(top,exclude).glaeda/apple-build/**")
    except (OSError, subprocess.SubprocessError) as error:
        kind = "inputs" if include_deleted else "Swift files"
        raise ValueError(f"Cannot select changed {kind} against {base!r}; "
                         "check the Git checkout and local base ref") from error
    # Interpreted custom-sidebar templates use `.swift` as their runtime file
    # extension, but are SwiftUI-style source snippets rather than Swift files
    # for the compiler. Keep them out of the native syntax preflight.
    fields = changed.split(b"\0")
    if fields[-1] != b"" or (len(fields) - 1) % 2:
        raise ValueError("Cannot decode changed Git paths; rerun from a valid checkout")
    records = list(zip(fields[0:-1:2], fields[1:-1:2]))
    # With --no-renames, each status has exactly one path. Fail closed if Git
    # produces an unexpected record instead of silently omitting an input.
    if any(not state or state[:1] not in (b"A", b"D", b"M", b"T", b"U", b"X", b"B")
           or not path for state, path in records):
        raise ValueError("Cannot decode changed Git paths; rerun from a valid checkout")
    new_paths = [p for p in untracked.split(b"\0") if p]

    def names(paths, swift_only=False):
        return sorted({
            os.fsdecode(p) for p in paths
            if p and (not swift_only or p.endswith(b".swift"))
            and b"/Resources/CustomSidebarTemplates/" not in p
            and b"Examples/CustomSidebars/" not in p
        })

    inputs = names([p for _, p in records] + new_paths)
    swift = names([p for state, p in records if state[:1] in (b"A", b"M")] + new_paths,
                  swift_only=True)
    return inputs, swift, {"base_ref": base, "base_sha": base_sha, "merge_base_sha": merge_base,
                           "excluded_untracked_prefixes": [".glaeda/apple-build/"],
                           "contents": "current working tree, including staged/unstaged and nonignored untracked files"}


def changed_files(repo, base, include_deleted=False):
    inputs, swift, evidence = discover_changed_paths(repo, base, include_deleted)
    return (inputs if include_deleted else swift), evidence


def changed_swift_files(repo, base, *, discovery=None):
    if discovery is None:
        return changed_files(repo, base)
    _, swift, evidence = discovery
    return swift, dict(evidence)


def stdin_swift_files(data):
    if data and not data.endswith(b"\0"):
        raise ValueError("--swift-stdin0 requires NUL-terminated paths; use git ... -z")
    return [os.fsdecode(p) for p in data.split(b"\0") if p.endswith(b".swift")]


def run(repo, selected, timeout, stream=sys.stdout, swift_files=None, swift_changed=None, swift_stdin0=None,
        affected=None, jobs=1):
    if not isinstance(jobs, int) or jobs < 1:
        raise ValueError("jobs must be a positive integer")
    before = receipt.observe(repo)
    affected_selection = None
    discovery = (discover_changed_paths(repo, affected, include_deleted=True)
                 if affected is not None and affected == swift_changed else None)
    if affected is not None:
        selected, affected_selection = affected_checks(repo, affected, discovery=discovery)
        affected_before = affected_inputs(repo, affected_selection["paths"])
        explain_affected(affected_selection, stream)
    names = list(swift_files or [])
    selection = {"explicit": bool(names)}
    if swift_changed is not None:
        changed, selection["changed"] = changed_swift_files(repo, swift_changed, discovery=discovery)
        names += changed
    if swift_stdin0 is not None:
        names += stdin_swift_files(swift_stdin0)
        selection["stdin0_sha256"] = receipt.digest(swift_stdin0)
    paths = swift_paths(repo, names)
    swift_requested = bool(paths) or swift_changed is not None or swift_stdin0 is not None
    selected = list(selected)
    if swift_requested and "swift-syntax" not in selected:
        selected.append("swift-syntax")
    if "swift-syntax" in selected and not swift_requested:
        raise ValueError("swift-syntax requires --swift FILE ..., --swift-changed [BASE], or --swift-stdin0")
    result = receipt.envelope()
    result["recipe"] = {"id": "cmux-fast-static-checks/v1", "revision": receipt.digest(Path(__file__).read_bytes()),
                        "claim_class": "pre_build_static_sanity",
                        "argv": ["python3", "scripts/verify-local.py"] +
                        [arg for name in selected for arg in ("--only", name)]}
    if affected is not None:
        result["recipe"]["argv"] = ["python3", "scripts/verify-local.py", "--affected", affected]
    if paths:
        result["recipe"]["argv"] += ["--swift"] + [str(p.relative_to(repo.resolve())) for p in paths]
    elif swift_changed is not None:
        result["recipe"]["argv"] += ["--swift-changed", swift_changed]
    elif swift_stdin0 is not None:
        result["recipe"]["argv"] += ["--swift-stdin0"]
    if jobs != 1:
        result["recipe"]["argv"] += ["--jobs", str(jobs)]
    result["source"]["repository"] = "cmux (caller-supplied checkout)"
    result["source"].update(before=before, head_sha=before["commit"], checkout_sha=before["commit"],
                             tree=before.get("tree"))
    result["environment"].update(platform=platform.system(), architecture=platform.machine(),
                                  configuration="static preflight", toolchain=None)
    executions = []
    items = [item for item in CHECKS if item[0] in selected]
    swift_before = observe_swift_inputs(repo, paths)
    compiler = shutil.which("swiftc") if paths else None
    cancelled = False
    if swift_requested:
        items.insert(0, ("swift-syntax", "parsing", f"Swift syntax ({len(paths)} selected files)",
                        ["swiftc", "-frontend", "-parse", "-swift-version", "5",
                         "-D", "DEBUG", "-enable-bare-slash-regex"] +
                        ["./" + str(p.relative_to(repo.resolve())) for p in paths]))
        if compiler:
            # A compiler that can parse the selected files is still useful
            # evidence when its version probe is slow or unavailable on a
            # hosted runner. Keep the receipt honest and distinguish that
            # from an absent compiler without making the guard flaky.
            result["environment"]["toolchain"] = "Swift (version probe unavailable)"
            try:
                version = subprocess.run([compiler, "--version"], capture_output=True, text=True,
                                         timeout=min(timeout, 5), check=True)
                description = (version.stdout + version.stderr).strip()
                if description:
                    result["environment"]["toolchain"] = description[:2048]
            except KeyboardInterrupt:
                cancelled = True
                receipt.check(result, "preparation").update(
                    status="interrupted", executed=True, evidence="Interrupted while observing swiftc --version")
            except (OSError, subprocess.SubprocessError):
                pass  # The parser command still determines this check's result.
    if not items:
        raise ValueError("at least one known check must be selected")
    def run_item(item):
        if item[0] == "swift-syntax" and not paths:
            execution = {"id": item[0], "phase": item[1], "argv": [], "tests": None,
                         "status": "skipped", "reason": "no_swift_inputs", "executed": False,
                         "cancelled": False, "elapsed_seconds": 0}
            output = "No Swift files selected; parsing skipped."
        elif item[0] == "swift-syntax" and compiler is None:
            execution = {"id": item[0], "phase": item[1], "argv": item[3], "tests": None,
                         "status": "unsupported", "executed": False, "cancelled": False,
                         "elapsed_seconds": 0}
            output = "swiftc is unavailable; select an installed Swift toolchain and retry."
        else:
            execution, output = execute(repo, item, timeout)
        return execution, output

    def report(item, execution, output):
        count = execution["tests"]
        details = f'; {count["executed"]} tests executed, {count["skipped"]} skipped' if count and count["executed"] is not None else ""
        print(f'{execution["status"].upper()} {item[0]} ({execution["elapsed_seconds"]:.2f}s{details})', file=stream)
        if execution["status"] != "passed":
            print(output[-8192:].rstrip(), file=stream)
        if execution["status"] not in ("passed", "skipped"):
            rerun = ["python3", "scripts/verify-local.py", "--only", item[0]]
            if item[0] == "swift-syntax":
                rerun += ["--swift"] + [str(p.relative_to(repo.resolve())) for p in paths]
            print(f"Rerun from this checkout: {shlex.join(rerun)}", file=stream)

    # CI can overlap independent static recipes on one runner. Keep the local
    # default serial so callers retain the historical output and Ctrl-C
    # behavior, while an explicit jobs value makes the speed tradeoff visible.
    if jobs == 1:
        for item in items:
            if cancelled:
                executions.append({"id": item[0], "phase": item[1], "argv": item[3],
                                   "status": "skipped", "executed": False, "tests": None})
                continue
            print(f"RUN {item[0]}: {item[2]}", file=stream, flush=True)
            execution, output = run_item(item)
            executions.append(execution)
            cancelled = execution["cancelled"]
            report(item, execution, output)
    else:
        if cancelled:
            executions = [{"id": item[0], "phase": item[1], "argv": item[3],
                           "status": "skipped", "executed": False, "tests": None}
                          for item in items]
        else:
            for item in items:
                print(f"RUN {item[0]}: {item[2]}", file=stream, flush=True)
            pool = None
            submitted = []
            results = {}

            def collect(index, item, value):
                execution, output = value
                results[index] = execution
                report(item, execution, output)
                stream.flush()

            try:
                pool = ThreadPoolExecutor(max_workers=min(jobs, len(items)))
                for item in items:
                    submitted.append((item, pool.submit(run_item, item)))
                futures = {future: index for index, (_, future) in enumerate(submitted)}
                for future in as_completed(futures):
                    index = futures[future]
                    collect(index, items[index], future.result())
            except KeyboardInterrupt:
                _CANCEL_REQUESTED.set()
                stop_active_processes()
                for _, future in submitted:
                    future.cancel()
                # A worker may have crossed Popen between the first snapshot
                # and future cancellation. Take one more snapshot before
                # waiting for every worker to settle.
                stop_active_processes()
                if pool is not None:
                    pool.shutdown(wait=True, cancel_futures=True)
                interrupted = ({"status": "interrupted", "executed": False,
                                "exit_code": None, "output_sha256": None, "tests": None,
                                "cancelled": True, "elapsed_seconds": 0})
                for index, (item, future) in enumerate(submitted):
                    if index in results:
                        continue
                    collect(
                        index, item,
                        (interrupted | {"id": item[0], "phase": item[1], "argv": item[3]},
                         "Interrupted before this check completed.")
                        if future.cancelled() else future.result()
                    )
                # Submission itself can be interrupted. Keep an explicit
                # receipt for every item that never reached the executor.
                for index in range(len(submitted), len(items)):
                    item = items[index]
                    collect(
                        index, item,
                        (interrupted | {"id": item[0], "phase": item[1], "argv": item[3]},
                         "Interrupted before this check was submitted.")
                    )
                cancelled = True
            except BaseException:
                # Reporting now happens while other checks may be running.
                # A closed diagnostic stream or unexpected worker error must
                # not leave those child processes running.
                _CANCEL_REQUESTED.set()
                stop_active_processes()
                if pool is not None:
                    pool.shutdown(wait=True, cancel_futures=True)
                raise
            else:
                pool.shutdown(wait=True)
            finally:
                _CANCEL_REQUESTED.clear()
            # Human feedback follows completion order; receipts retain recipe
            # order for deterministic consumers and timing comparisons.
            executions.extend(results[index] for index in range(len(items)))
    result["source"]["after"] = receipt.observe(repo)
    result["evidence"] = {"kind": "local_static_preflight", "executions": executions}
    if affected_selection is not None:
        affected_selection["inputs_before"] = affected_before
        affected_selection["inputs_after"] = affected_inputs(repo, affected_selection["paths"])
        result["evidence"]["affected_selection"] = affected_selection
    swift_after = observe_swift_inputs(repo, paths)
    if swift_requested:
        result["evidence"]["swift_inputs"] = {"before": swift_before, "after": swift_after}
        selection["paths"] = [str(p.relative_to(repo.resolve())) for p in paths]
        result["evidence"]["swift_selection"] = selection
    result["checks"].append({"phase": "static_analysis", "status": "skipped", "executed": False, "evidence": None})
    for phase in ("parsing", "tests", "static_analysis"):
        matching = [e for e in executions if e["phase"] == phase]
        if not matching:
            continue
        states = {e["status"] for e in matching}
        state = next((s for s in ("interrupted", "unsupported", "failed", "skipped") if s in states), "passed")
        receipt.check(result, phase).update(status=state, executed=any(e["executed"] for e in matching),
                                             evidence="evidence.executions")
    tests = [e for e in executions if e["phase"] == "tests"]
    result["tests"]["selection"] = [e["argv"][1] for e in tests]
    if tests and all(e["tests"] and e["tests"]["executed"] is not None for e in tests):
        for key in ("executed", "runner_reported", "skipped"):
            result["tests"][key] = sum(e["tests"][key] for e in tests)
    result = receipt.assess(result)
    states = {e["status"] for e in executions if e.get("reason") != "no_swift_inputs"}
    if cancelled:
        states.add("interrupted")
    status = next((s for s in ("interrupted", "unsupported", "failed", "skipped") if s in states),
                  "passed" if states else "skipped")
    qualifications = result["assessment"]["qualifications"]
    if paths and (swift_before != swift_after or any(p["sha256"] is None for p in swift_before + swift_after)):
        status = "interrupted"
        qualifications.append("selected_swift_source_drift_observed")
        print("Selected Swift input changed or became unreadable; rerun parsing.", file=stream)
    if affected_selection is not None and (
            affected_before != affected_selection["inputs_after"]
            or any(p["state"] == "unreadable" for p in affected_before)):
        status = "interrupted"
        qualifications.append("affected_input_drift_observed")
        print("Changed input drifted or was unreadable; rerun selection.", file=stream)
    if "source_drift_observed" in qualifications:
        status = "interrupted"
        print("Source changed during checks; rerun against the current checkout.", file=stream)
    if before["commit"] is None or result["source"]["after"]["commit"] is None:
        status = "unsupported"
        if any(observation.get("reason") == "git_observation_timeout"
               for observation in (before, result["source"]["after"])):
            print(f"Git source observation exceeded its {receipt.SOURCE_OBSERVATION_TIMEOUT}s budget; "
                  "check Git responsiveness in this checkout and rerun.", file=stream)
        else:
            print("Git source observations unavailable; run from a CMUX Git checkout.", file=stream)
    result["outcome"] = {"status": status, "scope": "selected preflight checks"}
    if status == "skipped" and not states:
        result["outcome"]["reason"] = "no_swift_inputs"
    print(f'{status.upper()}: {sum(e["executed"] for e in executions)}/{len(items)} selected checks ran. '
          'Native compilation, app tests and app launch were not checked.', file=stream)
    print("Next for Swift changes: use the normal native build/test workflow in CONTRIBUTING.md.", file=stream)
    return result


def main():
    parser = argparse.ArgumentParser(
        description="Fast pre-build checks: shared CI sanity checks, with optional Swift syntax parsing.",
        usage="%(prog)s [--all | --affected [BASE] | --only CHECK] [options]",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=f"""Start here:
  python3 scripts/verify-local.py                         Choose checks and parse changed Swift automatically
  python3 scripts/verify-local.py --all                   Full CI static recipe
  python3 scripts/verify-local.py --swift-changed origin/{INTEGRATION_BRANCH}  Include committed NEXT branch edits
  python3 scripts/verify-local.py --affected               Run affected static checks
  python3 scripts/verify-local.py --affected origin/{INTEGRATION_BRANCH} --list  Explain selection without running checks
  python3 scripts/verify-local.py --list                   Preview automatic selection
  python3 scripts/verify-local.py --all --list             Discover every check
  python3 scripts/verify-local.py --jobs 2                 Overlap two independent checks

Compose (use shell pipefail to preserve producer/check failures):
  git diff --name-only -z --diff-filter=ACMR HEAD -- |
    python3 scripts/verify-local.py --only swift-syntax --swift-stdin0 --receipt -

Defaults choose the nearest usable local default or {INTEGRATION_BRANCH} ref
from upstream and origin; no fetch. Missing base or CI uses the full static
recipe. Explicit selections override automatic selection.
Parsing is not typechecking or test execution. Empty Swift selections are skipped
(exit 0); a failed, interrupted or unsupported check exits nonzero.
Details and examples: docs/verification-receipts.md""")
    selection = parser.add_argument_group("check selection")
    selection.add_argument("--all", action="store_true", help="Run the full static recipe; Swift parsing remains opt-in")
    selection.add_argument("--only", action="append", metavar="CHECK", choices=[c[0] for c in CHECKS] + ["swift-syntax"],
                        help="Run this named check only; repeat to select several")
    selection.add_argument("--swift-changed", nargs="?", const="HEAD", metavar="BASE",
                        help="Parse dirty/new Swift files; with BASE, also include branch changes since its merge-base")
    selection.add_argument("--affected", nargs="?", const="HEAD", metavar="BASE",
                        help="Select static checks from changed inputs; unknown inputs run all checks; expiry policy always runs")
    selection.add_argument("--list", action="store_true", help="List check names and underlying commands without executing")
    composition = parser.add_argument_group("explicit selection and pipelines")
    composition.add_argument("--swift", nargs="+", action="extend", default=[], metavar="FILE",
                        help="Also parse these checkout-relative Swift files with the installed swiftc (no typecheck/build)")
    composition.add_argument("--swift-stdin0", action="store_true",
                        help="Read NUL-delimited checkout-relative paths from stdin, selecting only .swift files")
    composition.add_argument("--receipt", type=Path, help="Write JSON to this file (outside the source tree), or - for stdout")
    execution = parser.add_argument_group("execution")
    execution.add_argument("--repo", type=Path, default=Path(__file__).resolve().parents[1],
                           help="Trusted target checkout; its scripts execute locally (default: this checkout)")
    execution.add_argument("--timeout", type=float, default=60, help="Seconds per check (default 60)")
    execution.add_argument("--jobs", type=int, default=1,
                           help="Run independent checks concurrently (default 1; CI may use a bounded value)")
    args = parser.parse_args()
    if args.all and (args.affected is not None or args.only):
        parser.error("--all, --affected and --only are alternatives")
    automatic = None
    if not args.all and not args.only and args.affected is None:
        automatic = automatic_scope(args.repo.resolve(), os.environ)
        if automatic["mode"] == "affected":
            args.affected = automatic["base_ref"]
        if automatic["mode"] != "ci_full" and not (args.swift or args.swift_stdin0 or args.swift_changed is not None):
            args.swift_changed = automatic["base_ref"] or "HEAD"
        print(automatic["reason"], file=sys.stderr if args.receipt == Path("-") else sys.stdout)
    if args.affected is not None and args.only:
        parser.error("--affected and --only are alternatives; use --list to inspect affected checks")
    if args.list:
        chosen = args.only
        discovery = None
        if args.affected is not None:
            try:
                if args.affected == args.swift_changed:
                    discovery = discover_changed_paths(args.repo.resolve(), args.affected, include_deleted=True)
                chosen, evidence = affected_checks(args.repo.resolve(), args.affected, discovery=discovery)
            except ValueError as error:
                parser.error(str(error))
            explain_affected(evidence, sys.stdout)
        for name, phase, label, argv in CHECKS:
            if chosen is not None and name not in chosen:
                continue
            print(f"{name}: {label} [{phase}]\n  {' '.join(argv)}")
        if args.swift or args.swift_changed is not None or args.swift_stdin0:
            try:
                swift_names = list(args.swift)
                if args.swift_changed is not None:
                    swift_names += changed_swift_files(args.repo.resolve(), args.swift_changed,
                                                       discovery=discovery)[0]
                if args.swift_stdin0:
                    swift_names += stdin_swift_files(sys.stdin.buffer.read())
                swift_names = [str(p.relative_to(args.repo.resolve()))
                               for p in swift_paths(args.repo.resolve(), swift_names)]
            except ValueError as error:
                if automatic is None or automatic["mode"] != "full_fallback":
                    parser.error(str(error))
                swift_names = []
                print("Swift input discovery unavailable; supply a Git checkout or explicit files.")
            print(f"swift-syntax: Parse {len(swift_names)} selected Swift files [parsing]")
            for name in swift_names:
                print(f"  {name!r}")
        elif chosen is None or "swift-syntax" in chosen:
            print("swift-syntax: Optional parsing [--swift-changed [BASE], --swift-stdin0, or --swift FILE ...]")
        return 0
    if not math.isfinite(args.timeout) or args.timeout <= 0:
        parser.error("--timeout must be a finite positive number")
    if args.jobs < 1:
        parser.error("--jobs must be a positive integer")
    selected = args.only or [c[0] for c in CHECKS]
    json_stdout = args.receipt == Path("-")
    try:
        result = run(args.repo.resolve(), selected, args.timeout,
                     stream=sys.stderr if json_stdout else sys.stdout, swift_files=args.swift,
                     swift_changed=args.swift_changed, affected=args.affected,
                     swift_stdin0=sys.stdin.buffer.read() if args.swift_stdin0 else None,
                     jobs=args.jobs)
    except ValueError as error:
        parser.error(str(error))
    if automatic is not None:
        result["evidence"]["automatic_selection"] = automatic
    if args.receipt:
        encoded = json.dumps(result, indent=2, sort_keys=True) + "\n"
        if json_stdout:
            sys.stdout.write(encoded)
        else:
            args.receipt.write_text(encoded)
    return 0 if (result["outcome"]["status"] == "passed" or
                 result["outcome"].get("reason") == "no_swift_inputs") else 1


if __name__ == "__main__":
    sys.exit(main())
