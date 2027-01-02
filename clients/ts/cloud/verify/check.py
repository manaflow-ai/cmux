"""Run one local continuation check. A receipt is evidence for this component only."""

import argparse
import hashlib
import json
import math
import os
from pathlib import Path
import re
import subprocess
import tempfile
import time
import xml.etree.ElementTree as ET

CLIENT = Path(__file__).resolve().parents[1]
CONTROL = CLIENT.parents[2] / "cloud-ts"
# Pin each required test to its file, exact name and minimum assertion count.
SUITES = {
    "client": {
        "test/v3-connection-controller.test.ts": {
            "hydrates tail-first (limit=50), supports loadOlderHistory() pagination, and keeps useSyncExternalStore snapshots referentially stable": 26,
        },
        "test/v3-tail-replay.test.ts": {
            "supports forward delta catch-up (after_seq), detects truncation, and deduplicates live frames": 6,
        },
        "test/v3-prompt-outbox.test.ts": {
            "retries across simulated network drop with identical client_msg_id + request_hash and zero duplicate execution": 13,
            "throws StaleFencingEpochError fail-closed on 409 stale_fencing_epoch without retry storm": 3,
        },
    },
    "terminal": {"test/term.test.ts": {
        "a terminal survives its client: reattach resumes at the exact offset, with what was printed meanwhile": 2,
        "a principal of another team cannot reach the machine's terminals": 1,
    }},
    "preview": {"test/net.test.ts": {
        "preview answers a GET from a port on the machine, sandboxed": 7,
        "preview distinguishes a surviving server from a restart on the same port": 6,
    }},
}


def require(ok, message):
    if not ok:
        raise SystemExit(message)


def revision(root, *inputs):
    # A hook may set GIT_DIR, GIT_INDEX_FILE and GIT_WORK_TREE for a different checkout.
    def git(*args):
        return subprocess.check_output(["git", *args], cwd=root, text=True,
                                       env={"PATH": os.environ["PATH"]}).strip()

    require(Path(git("rev-parse", "--show-toplevel")) == root, f"Expected checkout root: {root}")
    status = git("status", "--porcelain", "--untracked-files=normal", "--", *inputs)
    require(not status, f"Use a clean component checkout for a revision-bound receipt: {root}")
    return git("rev-parse", "HEAD")


def checked_cases(report, suite):
    tree = ET.parse(report).getroot()
    require(tree.tag == "testsuites" and len(tree), "Empty Bun report")
    passed = {}
    seen = set()
    for node in tree.iter():
        if node.tag == "skipped":
            continue
        duration = float(node.get("time", "nan"))
        require(math.isfinite(duration) and duration >= 0, "Invalid test timing")
        file = node.get("file")
        if node.tag == "testcase":
            key = (file, node.get("name"))
            require(file in suite and node.get("name") and key not in seen, "Invalid test identity")
            seen.add(key)
            assertions = int(node.get("assertions", -1))
            if len(node):
                # A green Bun report can only mark a single filtered case, never a failure/error.
                require(len(node) == 1 and node[0].tag == "skipped" and len(node[0]) == 0
                        and assertions == 0, "Non-passing test or ambiguous outcome")
            else:
                require(assertions > 0, "Invalid test evidence")
                passed[key] = assertions
            continue
        allowed = {"testsuite"} if node is tree else {"testsuite", "testcase"}
        require(all(child.tag in allowed for child in node), "Unexpected suite child")
        cases = list(node.iter("testcase"))
        successes = sum(len(c) == 0 for c in cases)
        skipped = sum(c.find("skipped") is not None for c in cases)
        require(cases and int(node.get("tests", -1)) == len(cases) == successes + skipped
                and int(node.get("failures", -1)) == int(node.get("errors", 0)) == 0
                and int(node.get("skipped", -1)) == skipped
                and int(node.get("assertions", -1)) == sum(int(c.get("assertions", -1)) for c in cases)
                and (node is tree or all(c.get("file") == file for c in cases)), "Inconsistent Bun report")
    for file, tests in suite.items():
        for title, count in tests.items():
            require(passed.get((file, title), 0) >= count, f"Missing passing test: {title}")
    return [title for _, title in passed]


def parse_result(raw):
    def unique(pairs):
        fields = dict(pairs)
        require(len(fields) == len(pairs), "Duplicate fixture JSON field")
        return fields

    return json.loads(raw, object_pairs_hook=unique)


def home_schedule(data):
    fixed = dict(case="day", host="synthetic", commandOnly=True, directDiscovery=True, clean=True,
                 starts=1, commands=6, concurrentReads=2, sourceRepliesFenced=2, duplicateTicketsRefused=6,
                 consentRenewed=True, birthsPaused=True, staleDestinationRefused=True, usageFacts=2, epoch=2,
                 successorResponseMs=None)
    times = {"elapsedMs", "virtualMs", "capToRefusalMs", "capToPending409Ms", "capToRetirementMs"}
    costs = {"runningUsd", "pausedDiskUsd"}
    require(type(data) is dict and data.keys() == fixed.keys() | times | costs | {"markerSha256"}
            and all(type(data[k]) is type(v) and data[k] == v for k, v in fixed.items())
            and all(type(data[k]) is int and data[k] >= 0 for k in times)
            and data["virtualMs"] >= 86_400_000
            and all(type(data[k]) in (int, float) and math.isfinite(data[k]) and data[k] >= 0 for k in costs)
            and type(data["markerSha256"]) is str and re.fullmatch("[0-9a-f]{64}", data["markerSha256"]),
            "Incomplete command-only discovery proof")
    return {**fixed, "elapsedMs": data["elapsedMs"], "virtualMs": data["virtualMs"]}


def executable_digest(path):
    # A script may forward to a different mux on every invocation. This identifies only the
    # supplied native file, never a source checkout or the provenance of its build.
    data = path.read_bytes()
    native = (b"\x7fELF", b"\xcf\xfa\xed\xfe", b"\xca\xfe\xba\xbe", b"\xca\xfe\xba\xbf")
    require(data.startswith(native) and os.access(path, os.X_OK), "Expected a native mux executable")
    return hashlib.sha256(data).hexdigest()


def check(args, tmp):
    name = args.component
    root = CONTROL if name in ("preview", "terminal") else CLIENT
    repo = CLIENT.parents[2]
    inputs = (root.relative_to(repo), (CLIENT / "verify").relative_to(repo))
    result = {"schema": "cmux.continuation.v2", "component": name, "cmux": revision(repo, *inputs)}
    env = {"HOME": str(tmp), "PATH": os.environ["PATH"]}

    def run(*cmd, cwd=root):
        try:
            return subprocess.check_output(cmd, cwd=cwd, env=env, text=True).strip()
        except subprocess.CalledProcessError as error:
            raise SystemExit(f"{name} exited {error.returncode}, no receipt written") from error

    runtime = "node" if name == "home" else "bun"
    version = run(runtime, "--version")
    pattern = r"v24\.\d+\.\d+" if runtime == "node" else r"\d+\.\d+\.\d+"
    require(re.fullmatch(pattern, version), "Expected Node 24 or a Bun release")
    result["runtime"] = version
    if name in SUITES:
        suite = SUITES[name]
        report = tmp / "tests.xml"
        filters = [] if name == "client" else ["-t", "|".join(next(iter(suite.values())))]
        run("bun", "test", "--timeout=60000", "--reporter=junit", f"--reporter-outfile={report}",
            *(f"./{file}" for file in suite), *filters)
        result.update(tests=checked_cases(report, suite),
                      fixture="V3 client with stand-ins" if name == "client" else "Cloud TS local driver")
    elif name == "home":
        require(args.platform, "home requires --platform PATH to cmux-platform")
        platform = args.platform.resolve()
        # Workerd bundles shared server and sibling worker code. Exclude only Cargo build output.
        before = revision(platform, ".", ":!crates/**/target/")
        worker = platform / "workers/cmux-cloud-v2"
        output = run("node", "fixtures/check-dev-home.cjs", "--day", cwd=worker)
        marker = "PASS managed Home schedule "
        records = [line[len(marker):] for line in output.splitlines() if line.startswith(marker)]
        require(len(records) == 1, "Expected one Home schedule")
        result.update(platform=before, fixture="local Workerd", schedule=home_schedule(parse_result(records[0])))
        require(revision(platform, ".", ":!crates/**/target/") == before, "Platform checkout changed")
    else:
        require(args.mux, "mux requires --mux PATH to a local cmux-acpmux-v3-mux executable")
        binary = args.mux.resolve(strict=True)
        digest = executable_digest(binary)
        observed = parse_result(run("bun", "test/fixtures/continuation-mux.ts", str(binary)))
        require(type(observed) is dict and observed.keys() == {"guestCalls", "replyMs", "bunVersion"}
                and type(observed["guestCalls"]) is int and observed["guestCalls"] == 2
                and type(observed["replyMs"]) is int and observed["replyMs"] >= 0
                and observed["bunVersion"] == version and executable_digest(binary) == digest,
                "Invalid mux result or executable changed during check")
        result.update(suppliedExecutableSha256=digest, fixture="loopback mux with echo guest",
                      guestCalls=observed["guestCalls"], replyMs=observed["replyMs"])

    require(run(runtime, "-p", "process.version" if runtime == "node" else "Bun.version") == version,
            "Runtime version mismatch")
    if revision(repo, *inputs) != result["cmux"]:
        raise SystemExit("Checkout changed during check")
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("component", choices=[*SUITES, "home", "mux"])
    parser.add_argument("receipt", type=Path)
    parser.add_argument("--platform", type=Path)
    parser.add_argument("--mux", type=Path)
    args = parser.parse_args()
    if args.receipt.exists():
        parser.error("receipt already exists")
    start = time.monotonic()
    with tempfile.TemporaryDirectory() as home:
        result = check(args, Path(home))
    result.update(elapsedMs=round((time.monotonic() - start) * 1000), verdict="pass")
    # Atomic creation, never replace a prior receipt even under concurrent invocations.
    with tempfile.TemporaryDirectory(dir=args.receipt.parent) as stage:
        path = Path(stage) / "receipt"
        path.write_text(json.dumps(result, sort_keys=True) + "\n")
        path.chmod(0o444)
        os.link(path, args.receipt)


if __name__ == "__main__":
    main()
