#!/usr/bin/env python3
"""Name the kit's simulator test in flight when the ios-kit step's xcodebuild is killed.

Run 49538421995's ios-kit step ended "Test crashed with signal term" with xcodebuild -quiet, so no log said which test
was running. The step pipes xcodebuild's whole output through `stamp` into a side log, then on a failing exit or a
TERM runs `report` on that log.

  xcodebuild test ... 2>&1 | python3 -I ci/ios_kit_inflight.py stamp > LOG
      each line, prefixed with the whole seconds since start and a tab, flushed per read, so the log is current when
      the step is killed
  python3 -I ci/ios_kit_inflight.py report LOG
      one `::error title=ios-kit test in flight::` line for each test that started and had not ended at the first
      kill line (signal term/kill, unexpected exit, a time allowance exceeded, a restart) or at the log's last line;
      always exits 0

Tested by tests/test_ci_ios_kit_inflight.py.
"""

from __future__ import annotations

import os
import re
import sys
import time

STARTED = re.compile(r"Test [Cc]ase '([^']+)' started")
ENDED = re.compile(r"Test [Cc]ase '([^']+)' (?:passed|failed|skipped)")
BROKE = re.compile(r"signal (?:term|kill|int|abrt|segv)|unexpected exit|exceeded execution time allowance|"
                   r"Restarting after", re.I)
ERROR = "::error title=ios-kit test in flight::"


def stamp() -> int:
    t0, rest, out = time.monotonic(), b"", sys.stdout.buffer
    while chunk := os.read(0, 65536):
        *lines, rest = (rest + chunk).split(b"\n")
        mark = b"%d\t" % int(time.monotonic() - t0)
        out.write(b"".join(mark + line + b"\n" for line in lines))
        out.flush()
    if rest:
        out.write(b"%d\t" % int(time.monotonic() - t0) + rest + b"\n")
    out.flush()
    return 0


def report(path: str) -> int:
    running: dict[str, int] = {}
    at: tuple[int, str] | None = None
    last = 0
    try:
        log = open(path, errors="replace")
    except OSError as err:
        print(f"ios-kit: no xcodebuild log to read ({err})")
        return 0
    with log:
        for raw in log:
            mark, tab, line = raw.rstrip("\n").partition("\t")
            if not tab or not mark.isdigit():
                continue
            last = int(mark)
            # A kill line first: xcodebuild reports the killed test as "failed ... (signal term)", and it was in flight.
            if BROKE.search(line):
                at = (last, line.strip()[:200])
                break
            if m := STARTED.search(line):
                running[m.group(1)] = last
            elif m := ENDED.search(line):
                running.pop(m.group(1), None)
    when = f"at {at[0]} s ({at[1]})" if at else "when its output ended"
    end = at[0] if at else last
    if not running:
        print(f"ios-kit: no simulator test was in flight {when}")
    for name, start in sorted(running.items(), key=lambda kv: kv[1]):
        print(f"{ERROR}{name} started at {start} s, still running {when} ({end - start} s in)")
    sys.stdout.flush()
    return 0


def main(argv: list[str]) -> int:
    if argv == ["stamp"]:
        return stamp()
    if len(argv) == 2 and argv[0] == "report":
        return report(argv[1])
    print("usage: ios_kit_inflight.py stamp | report LOG", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
