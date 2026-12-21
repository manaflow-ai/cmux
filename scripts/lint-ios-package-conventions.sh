#!/usr/bin/env bash
# lint-ios-package-conventions.sh
#
# Mechanical enforcement of the modular-refactor conventions (CLAUDE.md
# "Modern Swift concurrency" + "Package design discipline") over the iOS
# line: the mobile packages and the iOS app shell. ios/CmuxiOS (the rewritten
# app package) is not in scope yet.
#
# A finding is suppressed when the offending line, or one of the two lines
# above it, contains one of:
#   lint:allow            explicit, reviewed exception
#   TRANSITIONAL          marked migration shim (must die in a later wave)
# or, for the carve-out classes only (locks/dispatch/timer), a one-line
# justification comment mentioning "carve-out" or "justification".
#
# Exit codes: 0 clean, 1 violations found.
set -uo pipefail

NAMESPACE_FIX=()
FILES_FROM=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --namespace-fix) NAMESPACE_FIX=(--fix); shift ;;
    --files-from)
      [ "$#" -ge 2 ] || { echo "error: --files-from needs a path" >&2; exit 2; }
      FILES_FROM="$2"
      shift 2
      ;;
    -h|--help)
      echo "usage: $0 [--namespace-fix] [--files-from PATH]"
      exit 0
      ;;
    *) echo "error: unknown option: $1" >&2; exit 2 ;;
  esac
done

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

TARGET_FILES=()
if [ -n "$FILES_FROM" ]; then
  [ -f "$FILES_FROM" ] || { echo "error: files-from list does not exist: $FILES_FROM" >&2; exit 2; }
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    case "$path" in
      Packages/*.swift|ios/cmux/*.swift) [ -f "$path" ] || { echo "error: file does not exist: $path" >&2; exit 2; } ;;
      *) echo "error: scoped lint only accepts Packages/*.swift or ios/cmux/*.swift: $path" >&2; exit 2 ;;
    esac
    TARGET_FILES+=("$path")
  done < "$FILES_FROM"
  [ "${#TARGET_FILES[@]}" -gt 0 ] || exit 0
fi

BASELINE_FILE="scripts/lint-ios-package-conventions-baseline.txt"
SCOPES=()
for d in Packages/Shared/CMUXMobileCore Packages/iOS/CmuxMobile* ios/cmux; do
  [ -d "$d" ] && SCOPES+=("$d")
done

GLOBAL_SCOPES=()
for d in Packages/Shared/CMUXMobileCore Packages/iOS/CmuxMobile*; do
  [ -d "$d" ] && GLOBAL_SCOPES+=("$d")
done

fail=0
if ! python3 - "$BASELINE_FILE" "$FILES_FROM" --scopes ${SCOPES[@]+"${SCOPES[@]}"} --global-scopes ${GLOBAL_SCOPES[@]+"${GLOBAL_SCOPES[@]}"} <<'PY'
import os
import re
import sys

argv = sys.argv[1:]
baseline_file = argv[0]
files_from = argv[1]
rest = argv[2:]
scopes = []
global_scopes = []
mode = None
for tok in rest:
    if tok == "--scopes":
        mode = "scopes"
    elif tok == "--global-scopes":
        mode = "global"
    elif mode == "scopes":
        scopes.append(tok)
    elif mode == "global":
        global_scopes.append(tok)

baseline = set()
if os.path.isfile(baseline_file):
    with open(baseline_file, encoding="utf-8", errors="replace") as handle:
        for raw_line in handle:
            baseline.add(raw_line.rstrip("\n"))

target_files = None
if files_from:
    with open(files_from, encoding="utf-8", errors="replace") as handle:
        target_files = [line.rstrip("\n") for line in handle if line.rstrip("\n")]

SUPPRESSED_RE = re.compile(r"lint:allow|TRANSITIONAL")
CARVEOUT_RE = re.compile(r"lint:allow|TRANSITIONAL|carve-out|justification|sanctioned", re.I)
LEAD_WS_RE = re.compile(r"^[ \t\r\n\f\v]+")


def is_excluded(path):
    return (
        "/Tests/" in path
        or path.endswith("Tests.swift")
        or "/.build/" in path
    )


file_list_cache = {}


def files_for(scan_scopes):
    key = tuple(scan_scopes)
    cached = file_list_cache.get(key)
    if cached is not None:
        return cached
    if target_files is not None:
        out = []
        for f in target_files:
            if is_excluded(f):
                continue
            for sc in scan_scopes:
                if f.startswith(sc + "/"):
                    out.append(f)
                    break
        file_list_cache[key] = out
        return out
    out = []
    for sc in scan_scopes:
        if not os.path.isdir(sc):
            continue
        for dirpath, dirnames, filenames in os.walk(sc):
            dirnames[:] = sorted(
                d for d in dirnames if d not in (".build", "Tests") and not d.endswith(".xcstrings.d")
            )
            if "/Tests/" in (dirpath + "/") or dirpath.endswith("/Tests"):
                continue
            for fn in sorted(filenames):
                if not fn.endswith(".swift") or fn.endswith("Tests.swift"):
                    continue
                full = os.path.join(dirpath, fn)
                if not is_excluded(full):
                    out.append(full)
    file_list_cache[key] = out
    return out


file_text_cache = {}
file_lines_cache = {}


def read_text(path):
    text = file_text_cache.get(path)
    if text is None:
        try:
            with open(path, encoding="utf-8", errors="replace") as handle:
                text = handle.read()
        except OSError:
            text = ""
        if "\r" in text:
            text = text.replace("\r\n", "\n").replace("\r", "\n")
        file_text_cache[path] = text
    return text


def read_lines(path):
    lines = file_lines_cache.get(path)
    if lines is None:
        text = read_text(path)
        lines = (text[:-1] if text.endswith("\n") else text).split("\n") if text else []
        file_lines_cache[path] = lines
    return lines


RULES = [
    ("== singletons (no shared-singleton accessors) ==", [
        ("singleton", "ERROR", re.compile(r"static (?:let|var) (?:shared|standard|default)\b"), False, scopes,
         ("static let ", "static var ")),
    ]),
    ("== combine / old observation ==", [
        ("combine", "ERROR", re.compile(r"(?:(?:^|[^.])\b(?:import Combine|ObservableObject|PassthroughSubject|CurrentValueSubject)|(?:^|[^.\w])@Published)\b"), False, scopes,
         ("Combine", "Published", "ObservableObject", "PassthroughSubject", "CurrentValueSubject")),
    ]),
    ("== locks (use actors) ==", [
        ("lock", "ERROR", re.compile(r"\b(?:NSLock|NSRecursiveLock|OSAllocatedUnfairLock|os_unfair_lock|pthread_mutex_t|DispatchSemaphore|Mutex\()"), True, scopes,
         ("NSLock", "NSRecursiveLock", "OSAllocatedUnfairLock", "os_unfair_lock", "pthread_mutex_t", "DispatchSemaphore", "Mutex(")),
    ]),
    ("== dispatch as sync / timer hacks ==", [
        ("dispatch", "WARN", re.compile(r"\bDispatchQueue\.(?:main\.async|global)|DispatchQueue\(label"), True, scopes,
         ("DispatchQueue",)),
        ("timer", "ERROR", re.compile(r"\b(?:Timer\.scheduledTimer|asyncAfter)\b"), True, scopes,
         ("scheduledTimer", "asyncAfter")),
    ]),
    ("== KVO ==", [
        ("kvo", "ERROR", re.compile(r"addObserver\([^)]*forKeyPath"), False, scopes,
         ("addObserver(",)),
    ]),
    ("== untyped wire payloads ==", [
        ("untyped", "WARN", re.compile(r"\[String: Any\]"), True, scopes,
         ("[String: Any]",)),
    ]),
    ("== hardcoded global state in packages (inject instead) ==", [
        ("global", "WARN", re.compile(r"\b(?:UserDefaults\.standard|FileManager\.default|Bundle\.main)\b"), True, global_scopes,
         ("UserDefaults.standard", "FileManager.default", "Bundle.main")),
    ]),
    ("== free functions (scope functionality to a type) ==", [
        ("free-function", "ERROR", re.compile(r"^(?:@[A-Za-z()_ ]+ )?(?:public |internal |package |private |fileprivate )?func [a-zA-Z]"), False, scopes,
         ("func ",)),
    ]),
]

had_error = False
for header, specs in RULES:
    print(header)
    for rule, sev, pat, carve, scan_scopes, needles in specs:
        if not scan_scopes:
            continue
        for f in files_for(scan_scopes):
            text = read_text(f)
            if not any(n in text for n in needles):
                continue
            lines = read_lines(f)
            for idx, line in enumerate(lines):
                if not pat.search(line):
                    continue
                stripped_left = LEAD_WS_RE.sub("", line)
                if stripped_left.startswith("//"):
                    continue
                if carve:
                    ctx = "\n".join(lines[max(0, idx - 3):idx + 1])
                    if CARVEOUT_RE.search(ctx):
                        continue
                else:
                    ctx = "\n".join(lines[max(0, idx - 2):idx + 1])
                    if SUPPRESSED_RE.search(ctx):
                        continue
                fp = stripped_left[:90]
                if f"{rule}\t{f}\t{fp}" in baseline:
                    continue
                print(f"{sev:<7} {rule:<28} {f}:{idx + 1}  {fp}")
                if sev == "ERROR":
                    had_error = True

sys.exit(1 if had_error else 0)
PY
then
  fail=1
fi

echo "== namespace-enums and namespace-types =="
NS_TYPE_ROOTS=()
for d in Packages/*/*/Sources ios/cmux; do
  [ -d "$d" ] && NS_TYPE_ROOTS+=("$d")
done
NAMESPACE_FILES=()
if [ -n "$FILES_FROM" ]; then
  NAMESPACE_FILES=(--files-from "$FILES_FROM")
fi
# ${A[@]+"${A[@]}"}: macOS bash 3.2 treats an empty array as unset under set -u.
if ! python3 scripts/lint_swift_namespaces.py \
  --baseline scripts/lint-namespace-types-baseline.txt \
  --general-baseline "$BASELINE_FILE" \
  --ratchet scripts/lint-namespace-types-ratchet.txt \
  ${NAMESPACE_RATCHET_UPDATE:+--update-ratchet} \
  ${NAMESPACE_FIX[@]+"${NAMESPACE_FIX[@]}"} \
  ${NAMESPACE_FILES[@]+"${NAMESPACE_FILES[@]}"} \
  --enum-roots ${SCOPES[@]+"${SCOPES[@]}"} \
  --type-roots ${NS_TYPE_ROOTS[@]+"${NS_TYPE_ROOTS[@]}"}; then
  fail=1
fi

echo
if [ "$fail" = 1 ]; then
  echo "FAIL: convention violations found (ERROR lines above)."
  exit 1
fi
echo "OK: no unjustified convention violations."
