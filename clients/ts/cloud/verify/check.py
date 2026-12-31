"""Run one local continuation check. A receipt is evidence for this component only."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time
import xml.etree.ElementTree as ET

CLIENT = Path(__file__).resolve().parents[1]
CONTROL = CLIENT.parents[2] / "cloud-ts"
# Require positive evidence, including when Bun exits zero for an unmatched filter.
SUITES = {
    "client": (
        ["v3-connection-controller", "v3-tail-replay", "v3-prompt-outbox"],
        ["hydrates tail-first", "supports forward delta catch-up", "retries across simulated network drop",
         "throws StaleFencingEpochError fail-closed on 409 stale_fencing_epoch"],
    ),
    "terminal": (["term"], ["a terminal survives its client", "a principal of another team cannot reach"]),
    "preview": (["net"], ["preview answers a GET from a port on the machine, sandboxed"]),
}


def revision(directory):
    def git(*args):
        return subprocess.check_output(["git", *args], cwd=directory, text=True).strip()

    inputs = [".", str(CLIENT / "verify")] if directory == CONTROL else ["."]
    if git("status", "--porcelain", "--untracked-files=normal", "--", *inputs):
        raise SystemExit(f"Use a clean component checkout for a revision-bound receipt: {directory}")
    return git("rev-parse", "HEAD")


def check(args, tmp):
    name = args.component
    root = CONTROL if name in ("preview", "terminal") else CLIENT
    result = {"schema": "cmux.continuation.v1", "component": name, "cmux": revision(root)}
    env = {"HOME": str(tmp), "PATH": os.environ["PATH"]}

    def run(*cmd, cwd=root):
        try:
            return subprocess.check_output(cmd, cwd=cwd, env=env, text=True).strip()
        except subprocess.CalledProcessError as error:
            raise SystemExit(f"{name} exited {error.returncode}, no receipt written") from error

    if name in SUITES:
        files, required = SUITES[name]
        report = tmp / "tests.xml"
        filters = [] if name == "client" else ["-t", "|".join(required)]
        run("bun", "test", "--timeout=60000", "--reporter=junit", f"--reporter-outfile={report}",
            *(f"./test/{file}.test.ts" for file in files), *filters)
        passed = [c.attrib["name"] for c in ET.parse(report).iter("testcase")
                  if len(c) == 0 and int(c.get("assertions", 0)) > 0]
        for prefix in required:
            if not any(title.startswith(prefix) for title in passed):
                raise SystemExit(f"Missing passing test: {prefix}")
        result.update(runtime=run("bun", "--version"), tests=passed,
                      fixture="V3 client with stand-ins" if name == "client" else "Cloud TS local driver")
    elif name == "home":
        if not args.platform:
            raise SystemExit("home requires --platform PATH to cmux-platform")
        worker = args.platform.resolve() / "workers/cmux-cloud-v2"
        before = revision(worker)
        output = run("node", "fixtures/check-dev-home.cjs", "--day", cwd=worker)
        marker = "PASS managed Home schedule "
        [summary] = [json.loads(line[len(marker):]) for line in output.splitlines() if line.startswith(marker)]
        if (summary["case"] != "day" or summary["host"] != "synthetic" or summary["starts"] != 1
                or not all(summary[k] is True for k in ("clean", "directDiscovery", "commandOnly"))
                or revision(worker) != before):
            raise SystemExit("Missing command-only discovery proof")
        result.update(runtime=run("node", "--version"), platform=before, fixture="local Workerd", schedule=summary)
    else:
        if not args.mux:
            raise SystemExit("mux requires --mux PATH to a local cmux-acpmux-v3-mux executable")
        binary = args.mux.resolve(strict=True)
        digest = hashlib.sha256(binary.read_bytes()).hexdigest()
        observed = json.loads(run("bun", "test/fixtures/continuation-mux.ts", str(binary)))
        if observed["guestCalls"] != 2 or hashlib.sha256(binary.read_bytes()).hexdigest() != digest:
            raise SystemExit("Invalid mux result or binary changed during check")
        result.update(runtime=run("bun", "--version"), muxSha256=digest, fixture="loopback mux with echo guest", **observed)

    if revision(root) != result["cmux"]:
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
