#!/usr/bin/env python3
"""Compare trusted, saved release inputs offline. No workflow outputs or network calls.

Run python3 -IB scripts/cmux-next/release_tui_snapshot.py DIR --candidate SHA
--prepare-tag v1.2.3 --draft-id 123 --variants universal. DIR contains:

* resolver.env from release-resolve-cmux-tui-client.sh (its step outputs)
* preflight.json from release_tui_slice_preflight.py --json
* the selected manifest.json or manifest-universal.json and cmux-tui.version
  from that verified installation (the latter records original TUI producers)
* draft.json from the GitHub release by numeric ID

Verified means these records agree. This does not authenticate files, rehash
binaries, check live draft state or infer producers for companion binaries.
"""
from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import re
import signal
import stat
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
import release_tui_slice_preflight as slices

LIMIT = 1024 * 1024
EXIT = {"verified": 0, "missing": 1, "unavailable": 2, "invalid": 3}


def unique(pairs):
    result = {}
    for name, value in pairs:
        if name in result:
            raise ValueError("duplicate field")
        result[name] = value
    return result


def read_record(path):
    # Do not wait for a writer if a fixture is accidentally a FIFO.
    fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
    with os.fdopen(fd, "rb") as stream:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise ValueError("expected regular file")
        data = stream.read(LIMIT + 1)
    if len(data) > LIMIT:
        raise ValueError("oversized input")
    text = data.decode("utf-8")
    if path.suffix == ".json":
        record = json.loads(text, object_pairs_hook=unique)
        if not isinstance(record, dict):
            raise ValueError("expected object")
        return record
    return unique(line.split("=", 1) for line in text.splitlines() if line)


def inspect_snapshot(args, report):
    def read(name):
        try:
            return read_record(args.directory / name)
        except FileNotFoundError:
            report["missing"].append(name)
        except OSError:
            report["unavailable"].append(name)
        except (ValueError, RecursionError):
            report["invalid"].append(name)
        return None

    def check(ok, name):
        if not ok:
            report["invalid"].append(name)
        return ok

    variants = slices.expand_variants(args.variants)
    targets = slices.required_targets_for_variants(variants)
    report["targets"] = targets
    if not check(targets and slices.COMMIT_RE.fullmatch(args.candidate)
                 and re.fullmatch(r"v[0-9]+(?:\.[0-9]+){2,3}", args.prepare_tag)
                 and re.fullmatch("[1-9][0-9]{0,18}", args.draft_id), "release pins"):
        return

    draft = read("draft.json")
    if draft is not None:
        check(draft.get("draft") is True and type(draft.get("id")) is int
              and draft["id"] == int(args.draft_id) and draft.get("tag_name") == args.prepare_tag
              and draft.get("target_commitish") == args.candidate, "draft.json")

    resolver = read("resolver.env")
    plan = read("preflight.json")
    version = read("cmux-tui.version")
    if plan is None:
        return
    commit, key, name = (plan.get(k) for k in ("commit", "key", "manifest"))
    if not check(plan.get("schema") == slices.SCHEMA_VERSION
                 and all(isinstance(s, str) and slices.COMMIT_RE.fullmatch(s)
                         for s in (commit, key, plan.get("resolved_commit")))
                 and isinstance(name, str) and name in slices.ALLOWED_MANIFEST_NAMES
                 and plan.get("required_targets") == targets
                 and plan.get("variants") == variants, "preflight.json"):
        return
    report.update(commit=commit, resolved_commit=plan["resolved_commit"], key=key, manifest=name)
    check(plan.get("status") in ("PASS", "FAIL", "WARN")
          and type(plan.get("within_budget")) is bool, "preflight.json")
    if plan.get("status") == "PASS":
        rows = plan.get("arch_results")
        check(plan.get("arm64_only") is False and plan.get("exit_code") == 0
              and isinstance(rows, list) and len(rows) == len(targets)
              and all(isinstance(row, dict) and row.get("target") == target
                      and row.get("status") == "PASS" and row.get("missing") == []
                      and row.get("invalid_sha256") == []
                      and row.get("present") == [f"{b}-{target}" for b in slices.REQUIRED_BINARIES]
                      for row, target in zip(rows, targets)), "preflight.json")
    if resolver is not None:
        check(resolver.get("source_commit") == args.candidate and resolver.get("key") == key
              and resolver.get("commit") == plan["resolved_commit"], "resolver.env")

    manifest = read(name)
    if manifest is None:
        return
    binaries = manifest.get("binaries")
    if not check(manifest.get("commit") == commit and isinstance(binaries, dict), name):
        return
    adoption = manifest.get("adoptedFrom")
    if "adoptedFrom" in manifest:
        if not check(isinstance(adoption, dict) and adoption.get("treeKey") == key
                     and isinstance(adoption.get("commit"), str)
                     and slices.COMMIT_RE.fullmatch(adoption["commit"]), "adoptedFrom"):
            return
    if version is not None:
        check(version.get("source") == "release-manifest" and version.get("mode") == "tree"
              and version.get("commit") == commit and version.get("key") == key
              and version.get("url") == f"{slices.DEFAULT_BASE_URL}/{commit}/{name}",
              "cmux-tui.version")
        check(slices.SHA256_RE.fullmatch(version.get("sha256", "")) and version.get("adopted_from", "") ==
              (adoption["commit"] if adoption else ""), "cmux-tui.version provenance")
        report["installed_sha256"] = version.get("sha256")
    for target in targets:
        result = slices._evaluate_target(target, binaries, {})
        report["missing"].extend(result.missing)
        report["invalid"].extend(result.invalid_sha256)
        for binary in result.present:
            # The installer compares the raw manifest value to shasum output.
            digest = binaries[binary]
            if check(isinstance(digest, str) and slices.SHA256_RE.fullmatch(digest), binary):
                report["digests"][binary] = digest
        if version is None:
            continue
        field = "producer_arm64" if target.startswith("aarch64-") else "producer_x86_64"
        producer = version.get(field)
        if not producer:
            report["missing"].append(field)
        elif check(slices.COMMIT_RE.fullmatch(producer)
                   and (not adoption or adoption["commit"] == producer), field):
            report["tui_producers"][target] = producer

    if version is not None and len(report["tui_producers"]) == len(targets):
        match = re.match(r"^cmux(?:-tui)? [^()]+ \(([0-9a-f]{40})[;)]", version.get("version", ""))
        check(match and match[1] in report["tui_producers"].values(), "version")

    if plan.get("status") != "PASS" or plan.get("within_budget") is not True:
        if not report["missing"] and not report["invalid"]:
            report["unavailable"].append("passing preflight.json")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("directory", type=Path)
    parser.add_argument("--candidate", required=True)
    parser.add_argument("--prepare-tag", required=True)
    parser.add_argument("--draft-id", required=True)
    parser.add_argument("--variants", required=True)
    args = parser.parse_args()
    report = dict(scope="offline snapshot consistency", candidate=args.candidate,
                  tag=args.prepare_tag, draft_id=args.draft_id, digests={}, tui_producers={},
                  missing=[], unavailable=[], invalid=[])

    class Deadline(Exception):
        pass

    def expired(signum, frame):
        raise Deadline

    signal.signal(signal.SIGALRM, expired)
    signal.alarm(4)
    try:
        inspect_snapshot(args, report)
    except Deadline:
        report["unavailable"].append("snapshot read deadline")
    except ValueError:
        report["invalid"].append("variants")
    finally:
        signal.alarm(0)
    status = next((s for s in ("invalid", "unavailable", "missing") if report[s]), "verified")
    print(json.dumps(dict(report, status=status), sort_keys=True))
    return EXIT[status]


if __name__ == "__main__":
    sys.exit(main())
