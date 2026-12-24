#!/usr/bin/env python3
"""Context menu rows run registered actions, never inline handlers.

Lawrence 2026-10-19: right-click "New Tab Group" was broken while the
Cmd-Shift-P path worked; "eliminate this entire error class". A menu row
whose click runs its own selector or closure is a second path beside the
action the palette, shortcuts, the CLI and MCP run, and the two drift. Rows
come from `ActionRegistry.makeContextMenu` (an `ActionMenuPayload` with a
registered action id and the right-clicked target), so the menu and the
palette run the same handler on the same target.

This check counts the inline menu rows in each cmux-next source file: an
`NSMenuItem(...)` or `addItem(withTitle:...)` with an `action: #selector`.
The files that had them on 2026-10-19 are listed in
scripts/cmux-next/check-menu-actions-baseline.txt with their counts. A new
file with an inline row, or more inline rows in a listed file, fails. Moving
a row to the registry lowers a count; run with --update to rewrite the
baseline then (it never raises a count).

Usage: check-menu-actions.py [--update] [ROOT]
"""
import multiprocessing
import os
import re
import sys
import threading

SOURCES = "Packages/macOS/CmuxNext/Sources"
BASELINE = "scripts/cmux-next/check-menu-actions-baseline.txt"
# The registry builds every action row; the demo app and the Debug menu's Tab Bar Playground run
# fixture strips (TabStripDemo models), not the app's tabs, so they have no registry. The DEBUG-only
# Environment Secrets Playground edits fixture secrets, not app state, so it has none either.
EXEMPT = (
    "Packages/macOS/CmuxNext/Sources/CmuxNextActions/",
    "Packages/macOS/CmuxNext/Sources/CmuxNextTabs/Demo/",
    "Packages/macOS/CmuxNext/Sources/CmuxNextTabs/Playground/",
    "Packages/macOS/CmuxNext/Sources/CmuxNextCloudUI/EnvSecretsPlayground/",
)
ROW = re.compile(r"(NSMenuItem\s*\(|addItem\s*\(\s*withTitle\s*:)[^;{}]*?action\s*:\s*#selector", re.S)


def _usable_cpus():
    try:
        return len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        return os.cpu_count() or 1


def _collect_swift(root):
    base = os.path.join(root, SOURCES)
    if not os.path.isdir(base):
        return []
    sep = os.sep
    root_prefix = root.rstrip(sep) + sep
    prefix_len = len(root_prefix)
    exempt_dirs = tuple(os.path.join(root, prefix.rstrip("/")) + sep for prefix in EXEMPT)
    items = []
    stack = [base]
    while stack:
        directory = stack.pop()
        try:
            with os.scandir(directory) as it:
                entries = list(it)
        except OSError:
            continue
        for entry in entries:
            try:
                is_dir = entry.is_dir(follow_symlinks=True)
            except OSError:
                continue
            if is_dir:
                try:
                    is_link = entry.is_symlink()
                except OSError:
                    continue
                if not is_link and not (entry.path + sep).startswith(exempt_dirs):
                    stack.append(entry.path)
                continue
            if not entry.name.endswith(".swift"):
                continue
            path = entry.path
            rel = path[prefix_len:] if path.startswith(root_prefix) else os.path.relpath(path, root)
            if rel.startswith(EXEMPT):
                continue
            items.append((rel, path))
    items.sort(key=lambda pair: pair[0])
    return items


def _scan_batch(items):
    row_re = ROW
    out = []
    for rel, path in items:
        with open(path, "rb") as handle:
            raw = handle.read()
        if b"#selector" not in raw or (b"NSMenuItem" not in raw and b"addItem" not in raw):
            continue
        text = raw.decode("utf-8")
        if "\r" in text:
            text = text.replace("\r\n", "\n").replace("\r", "\n")
        n = len(row_re.findall(text))
        if n:
            out.append((rel, n))
    return out


def counts(root):
    items = _collect_swift(root)
    workers = min(_usable_cpus(), 8)
    if (
        len(items) >= 256
        and workers >= 2
        and sys.platform != "win32"
        and threading.active_count() == 1
        and getattr(sys.modules.get(__name__), "_scan_batch", None) is _scan_batch
    ):
        chunk_size = max(64, (len(items) + workers * 4 - 1) // (workers * 4))
        chunks = [items[i:i + chunk_size] for i in range(0, len(items), chunk_size)]
        try:
            ctx = multiprocessing.get_context("fork")
            pool = ctx.Pool(processes=workers)
        except (OSError, ValueError):
            pairs = _scan_batch(items)
        else:
            try:
                parts = pool.map(_scan_batch, chunks)
                pool.close()
                pool.join()
            except BaseException:
                pool.terminate()
                pool.join()
                raise
            pairs = [pair for part in parts for pair in part]
    else:
        pairs = _scan_batch(items)
    return dict(pairs)


def read_baseline(root):
    path = os.path.join(root, BASELINE)
    allowed = {}
    if os.path.exists(path):
        with open(path, encoding="utf-8") as handle:
            for line in handle:
                line = line.strip()
                if line and not line.startswith("#"):
                    count, rel = line.split(None, 1)
                    allowed[rel] = int(count)
    return allowed


def write_baseline(root, found, allowed):
    kept = {rel: min(n, allowed.get(rel, n)) for rel, n in found.items()}
    with open(os.path.join(root, BASELINE), "w", encoding="utf-8") as handle:
        handle.write("# Inline context menu rows allowed per file (scripts/cmux-next/check-menu-actions.py).\n")
        handle.write("# Lower a count when a row moves to ActionRegistry.makeContextMenu; never add a file.\n")
        for rel in sorted(kept):
            handle.write(f"{kept[rel]} {rel}\n")


def main(argv):
    update = "--update" in argv
    args = [a for a in argv if a != "--update"]
    root = os.path.abspath(args[0]) if args else os.getcwd()
    found, allowed = counts(root), read_baseline(root)
    if update:
        write_baseline(root, found, allowed if allowed else found)
        return 0
    failures = [f"{rel}: {n} inline menu row(s), {allowed.get(rel, 0)} allowed" for rel, n in sorted(found.items()) if n > allowed.get(rel, 0)]
    if failures:
        print("Context menu rows must run a registered action (ActionRegistry.makeContextMenu or makeMenuItem),")
        print("not an inline selector: a menu-only path drifts from the palette, shortcut and CLI path.")
        for failure in failures:
            # `error:` makes each its own error line, so a base red of this guard is matched against the base's
            # run of it (scripts/ci/base_red_excuse.py) instead of refusing every PR as "no error line to match".
            print(f"error: {failure}")
        return 1
    lowered = [rel for rel, n in allowed.items() if found.get(rel, 0) < n]
    if lowered:
        print("note: fewer inline rows than the baseline in " + ", ".join(sorted(lowered)) + "; run with --update to lock that in")
    print(f"ok: {sum(found.values())} inline menu rows in {len(found)} baselined files, none new")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
