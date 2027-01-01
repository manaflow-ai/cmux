#!/usr/bin/env python3
"""Expand/contract: fail a pull request that drops or renames a stored or served shape in the same release that
stops using it.

The web product (web/db, Drizzle on Postgres) and the cloud VM worker (workers/cmux-vm, its own Postgres schema and
its HTTP API) deploy while the previous build still runs: a rollout overlaps old and new, and a rollback runs the old
build on the new schema. A drop, rename or tightening that ships with the code that stops reading the old shape
breaks the build still running (or rolled back to) while CI stays green. backend/db/migrations already has this rule
(`-- phase: expand|contract`, backend/db/migrate.ts --lint); cmuxterm-hq RFD draft persisted-format-migrations
(Goal 3) extends it to web/db and workers/cmux-vm. Leo: "ok well we need to add better gracefulness for all our
various version changes".

Judged from git objects (BASE..HEAD), never the working tree:

  1. every migration the pull request adds under web/db/migrations/*/migration.sql or workers/cmux-vm/migrations/
     declares `-- phase: expand` or `-- phase: contract` in its leading comments (the backend marker).
  2. an expand migration holds only what the deployed build survives: no DROP (except DROP INDEX), RENAME, column
     TYPE change, SET NOT NULL, DROP DEFAULT, ADD COLUMN ... NOT NULL without DEFAULT, validated ADD CONSTRAINT,
     CREATE UNIQUE INDEX, TRUNCATE or DELETE on a table the same file did not create.
  3. a contract migration names the change that already stopped using the old shape (`-- contract-after: <PR or
     sha>`) and ships alone: the pull request changes no code under web/ or workers/cmux-vm/ except migrations,
     schema files and tests. The code change goes first, in an earlier release.
  4. workers/cmux-vm/openapi.json loses no operation and no schema property unless the base already marked it
     `"deprecated": true` (expand: mark it deprecated and stop relying on it; contract: remove it a release later).
     An older CLI or app still calls what the API served.
  5. ratchet: a migration already on disk keeps its contract-statement count at or under
     scripts/ci/db-expand-contract-baseline.tsv (existing migrations are grandfathered, never grown).

  db_expand_contract.py --base SHA [--head REF]
  db_expand_contract.py --write-baseline [--head REF]
"""
from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
BASELINE = "scripts/ci/db-expand-contract-baseline.tsv"
MIGRATION = re.compile(r"^(web/db/migrations/[^/]+/migration\.sql|workers/cmux-vm/migrations/[^/]+\.sql)$")
OPENAPI = "workers/cmux-vm/openapi.json"
AREAS = ("web/", "workers/cmux-vm/")
# What a contract pull request may change inside AREAS besides its migration: the schema it now declares, generated
# migration metadata, tests and docs.
CONTRACT_OK = re.compile(
    r"^(web/db/migrations/|workers/cmux-vm/migrations/|web/db/schema\.ts$|workers/cmux-vm/src/db/schema-[a-z-]+\.ts$"
    r"|workers/cmux-vm/openapi\.json$)"
    r"|(\.test\.tsx?|\.spec\.tsx?|\.md)$|/(test|tests|__tests__|lint-fixtures)/")
PHASE = re.compile(r"^\s*--\s*phase:\s*(expand|contract)\b", re.M | re.I)
AFTER = re.compile(r"^\s*--\s*contract-after:\s*(\S.*)$", re.M | re.I)

_IDENT = r'(?:"[^"]+"|[A-Za-z_][\w$]*)'
_NAME = rf"{_IDENT}(?:\s*\.\s*{_IDENT})?"
CREATE_TABLE = re.compile(rf"\bCREATE\s+(?:UNLOGGED\s+)?TABLE\s+(?:IF\s+NOT\s+EXISTS\s+)?({_NAME})", re.I)
ALTER_TABLE = re.compile(rf"^\s*ALTER\s+TABLE\s+(?:IF\s+EXISTS\s+)?(?:ONLY\s+)?({_NAME})", re.I)
UNIQUE_INDEX = re.compile(
    rf"\bCREATE\s+UNIQUE\s+INDEX\s+(?:CONCURRENTLY\s+)?(?:IF\s+NOT\s+EXISTS\s+)?(?:{_NAME}\s+)?ON\s+(?:ONLY\s+)?({_NAME})",
    re.I)
# (label, pattern): each a change the deployed build may not survive.
CONTRACT_RULES = [
    ("DROP", re.compile(r"\bDROP\s+(?!INDEX\b|NOT\s+NULL\b)(?:MATERIALIZED\s+)?"
                        r"(TABLE|COLUMN|SCHEMA|TYPE|VIEW|FUNCTION|TRIGGER|CONSTRAINT|SEQUENCE|DEFAULT)\b", re.I)),
    ("RENAME", re.compile(r"\bRENAME\b", re.I)),
    ("column TYPE change", re.compile(r"\bALTER\s+(?:COLUMN\s+)?" + _IDENT + r"\s+(?:SET\s+DATA\s+)?TYPE\b", re.I)),
    ("SET NOT NULL", re.compile(r"\bSET\s+NOT\s+NULL\b", re.I)),
    ("TRUNCATE", re.compile(r"^\s*TRUNCATE\b", re.I)),
    ("DELETE", re.compile(r"^\s*DELETE\s+FROM\b", re.I)),
]
ADD_COLUMN_NOT_NULL = re.compile(r"\bADD\s+(?:COLUMN\s+)?(?:IF\s+NOT\s+EXISTS\s+)?" + _IDENT + r"[^,;]*?\bNOT\s+NULL\b", re.I)
ADD_CONSTRAINT = re.compile(r"\bADD\s+CONSTRAINT\b", re.I)


def git(*args: str, check: bool = True) -> str:
    done = subprocess.run(["git", *args], cwd=REPO, capture_output=True, text=True, timeout=60)
    if check and done.returncode:
        raise SystemExit(f"db expand/contract: git {' '.join(args)} failed: {done.stderr.strip()}")
    return done.stdout if done.returncode == 0 else ""


def show(ref: str, path: str) -> str | None:
    done = subprocess.run(["git", "show", f"{ref}:{path}"], cwd=REPO, capture_output=True, text=True, timeout=60)
    return done.stdout if done.returncode == 0 else None


_ORIG_SHOW = show


def show_many(pairs: list[tuple[str, str]]) -> dict[tuple[str, str], str | None]:
    """Read many (ref, path) blobs in one `git cat-file --batch` fork (falls back to `show` if patched)."""
    unique = list(dict.fromkeys(pairs))
    if not unique:
        return {}
    if show is not _ORIG_SHOW or len(unique) == 1:
        return {pair: show(pair[0], pair[1]) for pair in unique}
    valid = [(ref, path) for ref, path in unique if "\n" not in ref and "\r" not in ref and "\n" not in path and "\r" not in path]
    if len(valid) != len(unique):
        return {pair: show(pair[0], pair[1]) for pair in unique}
    query = "".join(f"{ref}:{path}\n" for ref, path in valid).encode("utf-8")
    proc = subprocess.run(["git", "cat-file", "--batch"], cwd=REPO, input=query, capture_output=True, timeout=120)
    if proc.returncode != 0:
        return {pair: show(pair[0], pair[1]) for pair in unique}
    data = proc.stdout
    out: dict[tuple[str, str], str | None] = {}
    pos = 0
    for pair in valid:
        nl = data.find(b"\n", pos)
        if nl < 0:
            out[pair] = None
            continue
        header = data[pos:nl].decode("utf-8", errors="replace")
        pos = nl + 1
        parts = header.rsplit(" ", 2)
        if len(parts) == 3 and parts[1] in ("blob", "tree", "commit", "tag") and parts[2].isdigit():
            size = int(parts[2])
            body = data[pos : pos + size]
            pos += size + 1  # trailing newline after object payload
            out[pair] = body.decode("utf-8", errors="replace") if parts[1] == "blob" else None
        else:
            out[pair] = None
    return out


def strip_sql(sql: str) -> str:
    """SQL with comments, dollar-quoted bodies and string literals blanked (a function body's DROP is not a DDL)."""
    sql = re.sub(r"\$(\w*)\$.*?\$\1\$", " ", sql, flags=re.S)
    sql = re.sub(r"'(?:[^']|'')*'", "''", sql)
    sql = re.sub(r"/\*.*?\*/", " ", sql, flags=re.S)
    return re.sub(r"--[^\n]*", " ", sql)


def _norm(name: str) -> str:
    return re.sub(r'[\s"]', "", name).lower().split(".")[-1]


def contract_statements(sql: str) -> list[str]:
    """Each statement (with its reason) that the previous build may not survive; ALTERs of a table the same file
    creates are additions."""
    body = strip_sql(sql)
    created = {_norm(m.group(1)) for m in CREATE_TABLE.finditer(body)}
    found: list[str] = []
    for raw in body.split(";"):
        stmt = " ".join(raw.split())
        if not stmt:
            continue
        alter = ALTER_TABLE.match(stmt)
        if alter and _norm(alter.group(1)) in created:
            continue
        uniq = UNIQUE_INDEX.search(stmt)
        if uniq and _norm(uniq.group(1)) not in created:
            found.append(f"CREATE UNIQUE INDEX on existing {_norm(uniq.group(1))} can refuse the old build's writes: {stmt[:120]}")
            continue
        for label, rule in CONTRACT_RULES:
            if rule.search(stmt):
                found.append(f"{label}: {stmt[:120]}")
                break
        else:
            if alter and ADD_COLUMN_NOT_NULL.search(stmt) and not re.search(r"\bDEFAULT\b", stmt, re.I):
                found.append(f"ADD COLUMN ... NOT NULL without DEFAULT refuses the old build's inserts: {stmt[:120]}")
            elif alter and ADD_CONSTRAINT.search(stmt) and not re.search(r"\bNOT\s+VALID\b", stmt, re.I):
                found.append(f"ADD CONSTRAINT without NOT VALID checks rows the old build wrote: {stmt[:120]}")
    return found


def openapi_removals(base: str | None, head: str | None) -> list[str]:
    """Operations and schema properties BASE served, not deprecated there, that HEAD no longer serves."""
    if not base or not head:
        return []
    try:
        old, new = json.loads(base), json.loads(head)
    except json.JSONDecodeError as err:
        return [f"{OPENAPI} does not parse: {err}"]
    gone: list[str] = []
    verbs = {"get", "put", "post", "delete", "patch", "head", "options"}
    for path, ops in (old.get("paths") or {}).items():
        now = (new.get("paths") or {}).get(path) or {}
        for verb, op in ops.items():
            if verb in verbs and verb not in now and not (op or {}).get("deprecated"):
                gone.append(f"operation {verb.upper()} {path}")
    old_s = (old.get("components") or {}).get("schemas") or {}
    new_s = (new.get("components") or {}).get("schemas") or {}
    for name, schema in old_s.items():
        if name not in new_s:
            if not (schema or {}).get("deprecated"):
                gone.append(f"schema {name}")
            continue
        now_props = (new_s[name] or {}).get("properties") or {}
        for prop, spec in ((schema or {}).get("properties") or {}).items():
            if prop not in now_props and not (spec or {}).get("deprecated"):
                gone.append(f"property {name}.{prop}")
    return gone


def load_baseline(text: str | None) -> dict[str, int]:
    rows: dict[str, int] = {}
    for line in (text or "").splitlines():
        if line.strip() and not line.startswith("#"):
            path, count = line.split("\t")
            rows[path] = int(count)
    return rows


def migrations_at(ref: str) -> list[str]:
    out = git("ls-tree", "-r", "--name-only", ref, "--", "web/db/migrations", "workers/cmux-vm/migrations")
    return sorted(p for p in out.splitlines() if MIGRATION.match(p))


def write_baseline(head: str) -> int:
    lines = ["# path<TAB>contract statements in a migration already on disk (db_expand_contract.py --write-baseline).",
             "# Grandfathered, never grown: an edit may lower a count, not raise it. New migrations declare a phase."]
    paths = migrations_at(head)
    blobs = show_many([(head, path) for path in paths])
    for path in paths:
        n = len(contract_statements(blobs.get((head, path)) or ""))
        if n:
            lines.append(f"{path}\t{n}")
    (REPO / BASELINE).parent.mkdir(parents=True, exist_ok=True)
    (REPO / BASELINE).write_text("\n".join(lines) + "\n")
    print(f"db expand/contract: wrote {BASELINE} ({len(lines) - 2} rows)")
    return 0


def check(base: str, head: str) -> list[str]:
    errors: list[str] = []
    changed: dict[str, str] = {}
    for line in git("diff", "--name-status", "--no-renames", f"{base}...{head}").splitlines():
        status, _, path = line.partition("\t")
        changed[path] = status[:1]
    need_pairs: list[tuple[str, str]] = [(head, BASELINE)]
    for path, status in sorted(changed.items()):
        if MIGRATION.match(path) and status != "D":
            need_pairs.append((head, path))
    if OPENAPI in changed:
        need_pairs.append((base, OPENAPI))
        need_pairs.append((head, OPENAPI))
    blobs = show_many(need_pairs)
    baseline = load_baseline(blobs.get((head, BASELINE)))
    contracts: list[str] = []
    for path, status in sorted(changed.items()):
        if not MIGRATION.match(path) or status == "D":
            if status == "D" and MIGRATION.match(path):
                errors.append(f"{path}: a migration already shipped is deleted; databases that ran it keep its effects")
            continue
        sql = blobs.get((head, path)) or ""
        found = contract_statements(sql)
        if status == "M":
            allowed = baseline.get(path, 0)
            if len(found) > allowed:
                errors.append(f"{path}: an edit to a shipped migration raises its contract statements {allowed} -> "
                              f"{len(found)} ({BASELINE}); add a new migration instead")
            continue
        phase = PHASE.search(sql)
        if not phase:
            errors.append(f'{path}: declare "-- phase: expand" or "-- phase: contract" in its leading comments '
                          "(the backend/db/migrations rule)")
            continue
        if phase.group(1).lower() == "expand":
            for problem in found:
                errors.append(f'{path}: expand migration holds a contract change ({problem}); move it to a later '
                              '"-- phase: contract" migration once no deployed build uses the old shape')
        else:
            contracts.append(path)
            if not AFTER.search(sql):
                errors.append(f"{path}: a contract migration names the change that already stopped using the old "
                              'shape: "-- contract-after: <PR or sha>"')
    if contracts:
        code = [p for p, s in changed.items() if p.startswith(AREAS) and not CONTRACT_OK.search(p)]
        if code:
            shown = ", ".join(sorted(code)[:6]) + (f" and {len(code) - 6} more" if len(code) > 6 else "")
            errors.append(f"{', '.join(contracts)}: a contract migration ships alone, but this pull request also "
                          f"changes {shown}. Land the code that stops using the old shape first; the old build is "
                          "still running during the rollout and on a rollback")
    if OPENAPI in changed:
        for item in openapi_removals(blobs.get((base, OPENAPI)), blobs.get((head, OPENAPI))):
            errors.append(f'{OPENAPI}: {item} is removed while older clients may still use it; mark it "deprecated": '
                          "true first and remove it in a later release")
    return errors


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--base")
    ap.add_argument("--head", default="HEAD")
    ap.add_argument("--write-baseline", action="store_true")
    args = ap.parse_args(argv)
    if args.write_baseline:
        return write_baseline(args.head)
    if not args.base:
        ap.error("--base is required")
    errors = check(args.base, args.head)
    for e in errors:
        print(f"::error::db expand/contract: {e}")
    if not errors:
        print("db expand/contract: no contract change ships with its code, every new migration declares its phase")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
