#!/usr/bin/env bash
# Verify that a Release app built for the cx-f58x browser-data notary test
# (CMUX_NO_BROWSER_DATA_IMPORT, empty browser-sources.json) ships no browser
# target list: no other browser's Safe Storage Keychain names and no browser
# credential, cookie or history file names. The Chromium Embedded Framework
# is skipped: it is Chromium itself, carries its own profile file names, and
# shipped unchanged in the last accepted nightly-next build.
set -euo pipefail

app="${1:?usage: $0 /path/to/cmux.app}"
if [ ! -d "$app/Contents" ]; then
  echo "FAIL: not an app bundle: $app" >&2
  exit 1
fi

# cmux's own "cmux Safe Storage" Keychain item is allowed.
# Keep the exact pattern semantics of:
#   ([A-Z][A-Za-z0-9]*( [A-Z][A-Za-z0-9]*)* Safe Storage)|Login Data|logins\.json|key4\.db|cookies\.sqlite|places\.sqlite|Network/Cookies|Cookies\.binarycookies|"dataDirectories"
# Scanning every bundle file with mmap.find literal searches and run-scoped regex
# matching cuts the nightly Mac proof from ~105 s (serial grep -aoE per file) to ~1-2 s.
python3 -I - "$app" <<'PY'
from concurrent.futures import ThreadPoolExecutor
import mmap
import os
import re
import stat
import sys

app = sys.argv[1]
contents = os.path.join(app, "Contents")

LITERALS = (
    b"Login Data",
    b"logins.json",
    b"key4.db",
    b"cookies.sqlite",
    b"places.sqlite",
    b"Network/Cookies",
    b"Cookies.binarycookies",
    b'"dataDirectories"',
)
SAFE_STORAGE_LIT = b" Safe Storage"
SAFE_STORAGE_RE = re.compile(
    rb"[A-Z][A-Za-z0-9]*(?: [A-Z][A-Za-z0-9]*)* Safe Storage"
)
WORD_BYTES = frozenset(
    b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789 "
)
CEF_DIR = "Chromium Embedded Framework.framework"


def scan_file(item):
    rel, path, size = item
    if size <= 0:
        return None
    hits = set()
    try:
        with open(path, "rb") as fh:
            try:
                mm = mmap.mmap(fh.fileno(), 0, access=mmap.ACCESS_READ)
            except ValueError:
                return None
            with mm:
                mm_len = len(mm)
                for lit in LITERALS:
                    if mm.find(lit) != -1:
                        hits.add(lit.decode("ascii"))
                pos = 0
                while True:
                    idx = mm.find(SAFE_STORAGE_LIT, pos)
                    if idx == -1:
                        break
                    start = idx
                    while start > pos and mm[start - 1] in WORD_BYTES:
                        start -= 1
                    end = idx + len(SAFE_STORAGE_LIT)
                    while end < mm_len and mm[end] in WORD_BYTES:
                        end += 1
                    for match in SAFE_STORAGE_RE.finditer(mm[start:end]):
                        text = match.group(0).decode("ascii")
                        if text != "cmux Safe Storage":
                            hits.add(text)
                    pos = end
    except OSError:
        return None
    if not hits:
        return None
    return rel, sorted(hits)


files = []
for root, dirs, fnames in os.walk(contents, followlinks=False):
    dirs[:] = [d for d in dirs if d != CEF_DIR]
    for name in fnames:
        if name == CEF_DIR:
            continue
        path = os.path.join(root, name)
        try:
            st = os.lstat(path)
        except OSError:
            continue
        if not stat.S_ISREG(st.st_mode):
            continue
        files.append((os.path.relpath(path, app), path, st.st_size))

files.sort(key=lambda item: item[0])

failures = 0
max_workers = min(os.cpu_count() or 4, 8)
with ThreadPoolExecutor(max_workers=max_workers) as pool:
    for result in pool.map(scan_file, files):
        if result is None:
            continue
        rel, hits = result
        sys.stderr.write(f"{rel}:\n")
        for hit in hits:
            sys.stderr.write(f"  {hit}\n")
        failures += 1

if failures:
    sys.stderr.write(
        f"FAIL: {failures} file(s) still carry browser-data import targets\n"
    )
    sys.exit(1)

print(
    f"browser-data import targets absent from {app} "
    "(Chromium Embedded Framework excluded)"
)
PY
