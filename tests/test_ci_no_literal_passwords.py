#!/usr/bin/env python3
"""CI carries no fixed password: every database or cache a job starts gets a per-job random one.

Leo, 2026-12-06 (CI hardening): "Ok well just don't open these things to the internet + don't
have dummy passwords?"

Detector for that class. It fails any workflow, CI step file, CI script or compose file that
gives a literal value to a password-like key (*PASSWORD*, *PASSWD*, *_PASS, *SECRET*) or puts a
literal password in a URL (scheme://user:literal@). A value read from somewhere else passes:
`${{ secrets.X }}`, `${{ env.X }}`, `$VAR`, `${VAR}`, `$(openssl rand ...)`. The fix for a hit is
scripts/ci/scratch-db.sh (a random password per job, masked, the container bound to 127.0.0.1)
or a secret.

ALLOWED lists the literals that never reach a listening service, each with its reason.
"""

import os
import re
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

KEY = r"[A-Za-z0-9_]*(?:PASSWORD|PASSWD|_PASS|_PWD|SECRET|SECRET_KEY|SECRET_ACCESS_KEY|SECRET_SERVER_KEY)(?![A-Za-z0-9_])"
# KEY: value as a YAML mapping line, or KEY=value in shell, docker -e, toml and env files.
YAML_ASSIGN = re.compile(r"""^\s*(?:-\s+)?["']?(""" + KEY + r""")["']?\s*:\s+(\S.*)$""")
EQ_ASSIGN = re.compile(r"""(?:^|[\s"'(])(?:export\s+|-e\s*)?(""" + KEY + r""")=(["']?[^\s"']*)""")
URL = re.compile(r"\b[a-z][a-z0-9+.-]*://([^\s/:@'\"]+):([^\s/@'\"]+)@([^\s/'\"]+)")

# A value counts as read from elsewhere when it starts with one of these.
INDIRECT = ("${{", "$", "\"$", "'$", "`", "{", "&", "*", "%", "!", "|", ">")

# (path, literal) -> reason. Keep each reason concrete.
ALLOWED = {
    ("ci/steps.toml", "STACK_SECRET_SERVER_KEY=ci-build-only"):
        "a build-time placeholder for next build; the build talks to no Stack server",
    (".github/workflows/ci-web.yml", "STACK_SECRET_SERVER_KEY=ci-build-only"):
        "a build-time placeholder for next build; the build talks to no Stack server",
    (".github/workflows/web-validation.yml", "STACK_SECRET_SERVER_KEY=ci-build-only"):
        "a build-time placeholder for next build; the build talks to no Stack server",
}
# Keys that merely end like a password key but hold no credential: key -> reason.
ALLOWED_KEYS = {
    "CMUX_TUI_PUBLISH_PASS": "names the publish pass (unix, windows), not a credential",
}
# Files whose literals are fixtures for a process that reaches no network service: path -> reason.
ALLOWED_PATHS = {
    "scripts/ci/tests/nightly-notes-restore.test.sh":
        "fixture AWS keys for a restore script that the test refuses before any R2 request",
    "scripts/ci/tests/r2-cache-multipart.test.sh":
        "a fixture AWS key for a fake curl; the test talks to no R2 endpoint",
}
# A URL to 127.0.0.1:1 (or localhost:1) is a build-time placeholder: nothing listens on port 1.
PORT_ONE = re.compile(r"^(?:127\.0\.0\.1|localhost):1$")


def tracked_files():
    out = subprocess.run(["git", "-C", ROOT, "ls-files", "-z"], capture_output=True, check=True).stdout
    for path in out.decode().split("\0"):
        if not path:
            continue
        base = os.path.basename(path)
        if path.startswith(".github/workflows/") and base.endswith((".yml", ".yaml")):
            yield path
        elif path.startswith(".github/actions/") and base.endswith((".yml", ".yaml", ".sh")):
            yield path
        elif path.startswith("ci/") and base.endswith((".toml", ".sh", ".yml", ".yaml")):
            yield path
        elif path.startswith("scripts/ci/") and base.endswith((".sh", ".yml", ".yaml", ".toml")):
            yield path
        elif re.match(r"^(?:docker-)?compose[\w.-]*\.ya?ml$", base) or re.match(r"^docker-compose[\w.-]*\.ya?ml$", base):
            yield path


def literal(value):
    v = value.strip()
    if v.startswith("#"):
        return None
    # Cut a trailing comment and a closing quote/bracket.
    v = re.split(r"\s+#", v, maxsplit=1)[0].strip().rstrip(",;)]}").strip()
    if v in ("", "''", '""', "|", ">", ">-", "|-", "null", "~"):
        return None
    if v.startswith(INDIRECT):
        return None
    return v


def scan_text(path, text):
    hits = []
    for n, line in enumerate(text.splitlines(), 1):
        stripped = line.strip()
        if stripped.startswith(("#", "//")):
            continue
        found = []
        m = YAML_ASSIGN.match(line)
        if m:
            found.append((m.group(1), m.group(2)))
        found += [(e.group(1), e.group(2)) for e in EQ_ASSIGN.finditer(line)]
        for key, value in found:
            if key in ALLOWED_KEYS:
                continue
            v = literal(value)
            if v is None:
                continue
            first = v.strip("'\"").split()[0] if v.strip("'\"") else ""
            if not first or first.startswith(INDIRECT):
                continue
            if (path, f"{key}={first}") in ALLOWED:
                continue
            hits.append((n, f"{key} is given the literal {first!r}"))
        for m in URL.finditer(line):
            user, pw, host = m.groups()
            if pw.startswith(("$", "{", "%24")):
                continue
            if PORT_ONE.match(host.split("/")[0]):
                continue
            hits.append((n, f"URL carries the literal password {pw!r} for {user}@{host}"))
    return hits


def self_test():
    bad = [
        "          POSTGRES_PASSWORD: cmux",
        "          MYSQL_ROOT_PASSWORD: scratch",
        "      DATABASE_URL: postgres://cmux:cmux@localhost:5432/cmux_test",
        "            -e POSTGRES_PASSWORD=cmux -e POSTGRES_USER=cmux img",
        "  REDIS_PASSWORD=hunter2",
        "          MYSQL_URL: mysql://root:scratch@127.0.0.1:3306/cmux_next",
    ]
    good = [
        "          POSTGRES_PASSWORD: ${{ secrets.PG }}",
        "          APPLE_CERTIFICATE_PASSWORD: ${{ secrets.APPLE_CERTIFICATE_PASSWORD }}",
        '          DATABASE_URL: postgres://cmux:${{ env.PGPASS }}@127.0.0.1:5432/cmux_test',
        '          export DATABASE_URL="postgres://cmux:${PGPASS}@127.0.0.1:5432/x"',
        "          -e POSTGRES_PASSWORD=\"$PGPASS\"",
        '          KEYCHAIN_PASSWORD="$(uuidgen)"',
        '          [ -n "$CLOUD_CAPTURE_STACK_PASSWORD" ] || exit 1',
        "          DATABASE_URL: postgres://cmux:cmux@127.0.0.1:1/cmux",
        "          DATABASE_URL: postgres://cmux@localhost:13000/cmux",
        "# POSTGRES_PASSWORD: cmux (comment)",
        '  echo "Missing APPLE_CERTIFICATE_PASSWORD: the DMG is signed" >&2',
        "          printf 'CMUX_UITEST_STACK_PASSWORD=%s\\n' \"$P\"",
        "      CMUX_DEPLOY_NO_SECRETS: 1",
        "          LIST_PASSES=3",
        "          AWS_SECRET_ACCESS_KEY: *cache-r2-secret",
        "          CF_R2_SECRET_ACCESS_KEY: ${{",
    ]
    for line in bad:
        assert scan_text("x.yml", line), f"self-test: missed {line!r}"
    for line in good:
        assert not scan_text("x.yml", line), f"self-test: flagged {line!r}: {scan_text('x.yml', line)}"


def main():
    self_test()
    failures = []
    for path in tracked_files():
        if path in ALLOWED_PATHS:
            continue
        try:
            with open(os.path.join(ROOT, path), encoding="utf-8", errors="replace") as f:
                text = f.read()
        except OSError:
            continue
        for n, why in scan_text(path, text):
            failures.append(f"{path}:{n}: {why}")
    if failures:
        print("Literal passwords in CI (tests/test_ci_no_literal_passwords.py). Generate one per job "
              "(scripts/ci/scratch-db.sh) or read a secret; a literal that never reaches a service goes in ALLOWED "
              "with its reason:", file=sys.stderr)
        for line in failures:
            print(f"  {line}", file=sys.stderr)
        return 1
    print("No literal passwords in CI workflows, steps, scripts or compose files.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
