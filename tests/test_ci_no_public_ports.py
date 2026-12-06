#!/usr/bin/env python3
"""CI publishes no port on every interface: a container a job starts listens on 127.0.0.1 only.

Leo, 2026-12-06 (CI hardening): "Ok well just don't open these things to the internet + don't
have dummy passwords?"

Detector for that class. It fails any workflow, CI step file, CI script or compose file that
publishes a container port without a loopback host address:
  - a `ports:` entry such as "5432:5432", "5432" or "0.0.0.0:5432:5432" (Docker binds those on
    0.0.0.0, every interface of the runner host);
  - `docker run -p 5432:5432` / `--publish 5432` without 127.0.0.1.
"127.0.0.1:5432:5432", "127.0.0.1::5432" and "[::1]:..." pass. The fix for a database is
scripts/ci/scratch-db.sh (loopback, a free host port, a random password per job).
"""

import os
import re
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

LOOPBACK = ("127.0.0.1:", "localhost:", "[::1]:", "::1:")
# docker run/create -p/--publish VALUE (also -p=VALUE, --publish=VALUE).
PUBLISH = re.compile(r"""(?:^|\s)(?:-p|--publish)(?:\s+|=)(["']?)([^\s"']+)\1""")
DOCKER = re.compile(r"\b(?:docker|podman)\b[^#\n]*\b(?:run|create)\b")
PORTS_KEY = re.compile(r"^(\s*)(?:-\s+)?ports\s*:\s*(.*)$")
LIST_ITEM = re.compile(r"""^(\s*)-\s+(.*)$""")
# What a published port looks like: a number, a range, a ${VAR}, optionally host:/ip: prefixed, /proto.
PORT_SPEC = re.compile(r"""^[\w.\[\]:${}\-]+(?:/(?:tcp|udp|sctp))?$""")
# A `-p` value that is a publish: [ip:][host:]container, the container side a port, a range or a $VAR (not `-p crate`).
DOCKER_SPEC = re.compile(r"""^(?:[\w.\[\]${}]*:)*(?:\d+(?:-\d+)?|\$\{?\w+\}?)(?:/(?:tcp|udp|sctp))?$""")


def tracked_files():
    out = subprocess.run(["git", "-C", ROOT, "ls-files", "-z"], capture_output=True, check=True).stdout
    for path in out.decode().split("\0"):
        if not path:
            continue
        base = os.path.basename(path)
        if path.startswith(".github/") and base.endswith((".yml", ".yaml", ".sh")):
            yield path
        elif path.startswith(("ci/", "scripts/ci/", "scripts/e2e/")) and base.endswith((".sh", ".yml", ".yaml", ".toml")):
            yield path
        elif re.match(r"^(?:docker-)?compose[\w.-]*\.ya?ml$", base):
            yield path


def public(spec):
    s = spec.strip().strip("'\"")
    if not s or s.startswith(("$", "${{")) and ":" not in s:
        # A whole value read from elsewhere ("${{ matrix.port }}") is judged where it is made.
        return False
    return not s.startswith(LOOPBACK)


def clean(value):
    v = re.split(r"\s+#", value, maxsplit=1)[0].strip()
    return v.strip("'\"")


def scan_text(path, text):
    hits = []
    lines = text.splitlines()
    in_docker = False
    in_ports = None  # indent of the `ports:` key while reading its list
    for n, line in enumerate(lines, 1):
        stripped = line.strip()
        if stripped.startswith("#"):
            continue
        if in_ports is not None:
            m = LIST_ITEM.match(line)
            indent = len(line) - len(line.lstrip())
            if m and indent >= in_ports:
                spec = clean(m.group(2))
                if PORT_SPEC.match(spec) and public(spec):
                    hits.append((n, f"ports entry {spec!r} publishes on every interface"))
                continue
            if stripped and indent <= in_ports:
                in_ports = None
        m = PORTS_KEY.match(line)
        if m:
            rest = clean(m.group(2))
            if rest.startswith("["):
                for spec in rest.strip("[]").split(","):
                    spec = clean(spec)
                    if spec and public(spec):
                        hits.append((n, f"ports entry {spec!r} publishes on every interface"))
            elif rest == "":
                in_ports = len(line) - len(line.lstrip())
            continue
        # Only the docker run/create command itself (up to ;, &&, || or |) and its continued lines: a `cargo -p`
        # or `mkdir -p` elsewhere on the line publishes nothing.
        d = DOCKER.search(line)
        segment = line[d.end():] if d else (line if in_docker else "")
        cut = re.search(r"&&|\|\||;|\|", segment)
        if cut:
            segment = segment[:cut.start()]
            in_docker = False
        else:
            in_docker = bool(segment) and line.rstrip().endswith("\\")
        for p in PUBLISH.finditer(segment):
            spec = p.group(2)
            if DOCKER_SPEC.match(spec) and public(spec):
                hits.append((n, f"docker publish {spec!r} binds every interface"))
    return hits


def self_test():
    bad = [
        'ports: ["5432:5432"]',
        "ports: [5432:5432]",
        "ports:\n  - 5432:5432",
        'ports:\n  - "${CMUX_DB_PORT}:5432"',
        "ports:\n  - 0.0.0.0:3306:3306",
        "ports:\n  - 6379",
        'ports:\n  - "28180:8080/tcp"',
        'docker run -d -p 5432:5432 postgres',
        'docker run -d --publish=8080:80 nginx',
        'docker run -d \\\n  -p 5432:5432 \\\n  postgres',
    ]
    good = [
        'ports: ["127.0.0.1:5432:5432"]',
        "ports:\n  - 127.0.0.1::5432",
        'ports:\n  - "127.0.0.1:${CMUX_DB_PORT}:5432"',
        'docker run -d -p "127.0.0.1::$cport" postgres',
        "docker run -d -p 127.0.0.1:8080:80 nginx",
        "ssh -p 2222 host",
        "# ports: [5432:5432]",
        "docker run --rm img",
        "docker run --rm img cargo test -p cmux-tui",
        "docker run --rm img \\\n  sh -c 'mkdir -p /x' && cargo build -p y",
        "cargo build \\\n  -p cmux-tui",
    ]
    for t in bad:
        assert scan_text("x.yml", t), f"self-test: missed {t!r}"
    for t in good:
        assert not scan_text("x.yml", t), f"self-test: flagged {t!r}: {scan_text('x.yml', t)}"


def main():
    self_test()
    failures = []
    for path in tracked_files():
        try:
            with open(os.path.join(ROOT, path), encoding="utf-8", errors="replace") as f:
                text = f.read()
        except OSError:
            continue
        for n, why in scan_text(path, text):
            failures.append(f"{path}:{n}: {why}")
    if failures:
        print("Ports published on every interface in CI (tests/test_ci_no_public_ports.py). Bind 127.0.0.1 "
              "(\"127.0.0.1::5432\"), or start the database with scripts/ci/scratch-db.sh:", file=sys.stderr)
        for line in failures:
            print(f"  {line}", file=sys.stderr)
        return 1
    print("No CI port is published on every interface.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
