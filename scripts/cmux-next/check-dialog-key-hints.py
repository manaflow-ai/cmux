#!/usr/bin/env python3
"""Dialog key hints (u2647): every dialog button shows the key that presses it.

Each dialog, sheet, confirmation and approval button goes through one shared component that draws
the key and binds it, so a button never presses on a key it does not show:

  native dialogs   CmuxDialogSpec / CmuxDialogButtonView (CmuxNextDesign/Dialog), which derive the
                   key from CmuxDialogKeys
  AppKit sheets    ThemedBezelButton.keyHint (binds keyEquivalent and draws the keycap)
  SwiftUI sheets   CmuxDialogActionButton(title, hint:)
  web dialogs      ui/DialogButton (webviews/src/ui/DialogButton.tsx)

Fails on a dialog button made around them:
  swift-shortcut   `.keyboardShortcut(.defaultAction|.cancelAction)` on a plain SwiftUI Button
  swift-key        `keyEquivalent = "\\r"` or `"\\u{1b}"` set by hand on an NSButton
  swift-system     SwiftUI `.alert(` / `.confirmationDialog(` or `NSAlert(`: system dialogs that
                   cannot show their keys (R96: every dialog is a cmux dialog)
  web-button       a raw <button> with a dialog button class in a file that renders <Dialog>,
                   <Sheet> or <FormDialog>
A line (or the line above it) holding `dialog-keys-exempt: <reason>` is skipped.

  python3 scripts/cmux-next/check-dialog-key-hints.py [REPO_ROOT]
"""
import multiprocessing
import os
import re
import sys
import threading

SWIFT_ROOT = os.path.join("Packages", "macOS", "CmuxNext", "Sources")
WEB_ROOT = os.path.join("webviews", "src")
# What this check reads. scripts/web_lint_prepush.py runs it alone when a push touches one (declared_inputs()).
INPUTS = ("Packages/macOS/CmuxNext/Sources/**/*.swift", "webviews/src/**/*.tsx")
# The shared components themselves.
SWIFT_OWNERS = (
    os.path.join("CmuxNextDesign", "Dialog") + os.sep,
    os.path.join("CmuxNextDesign", "ThemedControls.swift"),
)
WEB_OWNERS = (os.path.join("ui", "DialogButton.tsx"),)
EXEMPT = "dialog-keys-exempt:"

SWIFT_RULES = [
    ("swift-shortcut", re.compile(r"\.keyboardShortcut\(\s*\.(defaultAction|cancelAction)\b"),
     "a dialog button binds Return/Escape through CmuxDialogActionButton(title, hint:), which also shows the key"),
    ("swift-key", re.compile(r"keyEquivalent\s*=\s*\"(\\r|\\u\{1[bB]\})\""),
     "set `button.keyHint = .return/.escape` on a ThemedBezelButton (or use CmuxDialogButtonView(standalone:)), which also shows the key"),
    ("swift-system", re.compile(r"^\s*\.(alert|confirmationDialog)\(|\bNSAlert\s*\("),
     "a system alert cannot show its keys: present a CmuxDialogSpec through CmuxDialogCenter"),
]
WEB_DIALOG = re.compile(r"<(Dialog|Sheet|FormDialog)\b")
WEB_BUTTON = re.compile(r"<button\b")
WEB_DIALOG_CLASS = re.compile(r"className=\"[^\"]*\b(hc-text-button|cloud-button|ve-button|lg-form-button)\b")


def exempt(lines, index):
    return EXEMPT in lines[index] or (index > 0 and EXEMPT in lines[index - 1])


_SWIFT_NEEDLES_B = (b".keyboardShortcut(", b"keyEquivalent", b".alert(", b".confirmationDialog(", b"NSAlert")
_WEB_DIALOG_NEEDLES_B = (b"<Dialog", b"<Sheet", b"<FormDialog")


def _swift_dialog_chunk(chunk):
    out = []
    for path, rel_root in chunk:
        with open(path, "rb") as handle:
            raw = handle.read()
        if not any(tok in raw for tok in _SWIFT_NEEDLES_B):
            continue
        text = raw.decode("utf-8")
        if "\r" in text:
            text = text.replace("\r\n", "\n").replace("\r", "\n")
        lines = text.split("\n")
        for index, line in enumerate(lines):
            code = line.split("//", 1)[0] if not line.lstrip().startswith("///") else ""
            for rule, pattern, fix in SWIFT_RULES:
                if pattern.search(code) and not exempt(lines, index):
                    out.append((rel_root, index + 1, rule, fix))
    return out


def swift_findings(root):
    root_norm = os.path.normpath(root)
    base = os.path.join(root_norm, SWIFT_ROOT)
    work = []
    if os.path.isdir(base):
        sr_clean = SWIFT_ROOT.strip("/")
        sr_prefix = "" if not sr_clean or sr_clean == "." else f"{sr_clean}/"
        stack = [(base, "")]
        while stack:
            cur, rel_base = stack.pop()
            subdirs = []
            swifts = []
            try:
                with os.scandir(cur) as it:
                    for entry in it:
                        name = entry.name
                        try:
                            if entry.is_dir(follow_symlinks=False):
                                subdirs.append((entry.path, f"{rel_base}{name}/"))
                                continue
                        except OSError:
                            continue
                        if not name.endswith(".swift"):
                            continue
                        relative = f"{rel_base}{name}"
                        if relative.startswith(SWIFT_OWNERS):
                            continue
                        swifts.append((name, entry.path, f"{sr_prefix}{relative}"))
            except OSError:
                continue
            if swifts:
                swifts.sort(key=lambda item: item[0])
                for _, path, rel_root in swifts:
                    work.append((path, rel_root))
            for item in reversed(subdirs):
                stack.append(item)

    workers = min(os.cpu_count() or 1, 8)
    if (
        len(work) >= 256
        and workers >= 2
        and threading.active_count() == 1
        and getattr(sys.modules.get(__name__), "_swift_dialog_chunk", None) is _swift_dialog_chunk
    ):
        chunk_size = max(64, (len(work) + workers * 4 - 1) // (workers * 4))
        chunks = [work[i:i + chunk_size] for i in range(0, len(work), chunk_size)]
        try:
            ctx = multiprocessing.get_context("fork")
            with ctx.Pool(processes=workers) as pool:
                parts = pool.map(_swift_dialog_chunk, chunks)
        except (OSError, ValueError):
            parts = [_swift_dialog_chunk(work)]
    else:
        parts = [_swift_dialog_chunk(work)]
    for part in parts:
        yield from part


def web_findings(root):
    root_norm = os.path.normpath(root)
    base = os.path.join(root_norm, WEB_ROOT)
    root_prefix = root_norm.rstrip(os.sep) + os.sep
    root_prefix_len = len(root_prefix)
    web_work = []
    if os.path.isdir(base) and "node_modules" not in base:
        stack = [(base, "")]
        while stack:
            cur, rel_base = stack.pop()
            subdirs = []
            tsx_files = []
            try:
                with os.scandir(cur) as it:
                    for entry in it:
                        name = entry.name
                        try:
                            if entry.is_dir(follow_symlinks=False):
                                if name != "node_modules":
                                    subdirs.append((entry.path, f"{rel_base}{name}/"))
                                continue
                        except OSError:
                            continue
                        if not name.endswith(".tsx") or name.endswith((".test.tsx", ".gallery.tsx")):
                            continue
                        relative = f"{rel_base}{name}"
                        if relative in WEB_OWNERS:
                            continue
                        tsx_files.append((name, entry.path))
            except OSError:
                continue
            if tsx_files:
                tsx_files.sort(key=lambda item: item[0])
                for _, path in tsx_files:
                    web_work.append(path)
            for item in reversed(subdirs):
                stack.append(item)
    for path in web_work:
        if True:
            with open(path, "rb") as handle:
                raw = handle.read()
            if b"<button" not in raw or not any(tok in raw for tok in _WEB_DIALOG_NEEDLES_B):
                continue
            text = raw.decode("utf-8")
            if "\r" in text:
                text = text.replace("\r\n", "\n").replace("\r", "\n")
            if not WEB_DIALOG.search(text):
                continue
            rel_root = path[root_prefix_len:] if path.startswith(root_prefix) else os.path.relpath(path, root)
            lines = text.split("\n")
            for index, line in enumerate(lines):
                if not WEB_BUTTON.search(line):
                    continue
                # The opening tag may span lines: read up to its end.
                tag = " ".join(lines[index:index + 8]).split(">", 1)[0]
                if WEB_DIALOG_CLASS.search(tag) and not exempt(lines, index):
                    yield (rel_root, index + 1, "web-button",
                           "use <DialogButton dialogKey=...> from ui/DialogButton, which shows and names the key")


def main(argv):
    root = os.path.abspath(argv[1] if len(argv) > 1 else os.path.join(os.path.dirname(__file__), "..", ".."))
    findings = list(swift_findings(root)) + list(web_findings(root))
    for path, line, rule, fix in findings:
        print(f"{path}:{line}: {rule}: {fix}", file=sys.stderr)
    if findings:
        print(f"check-dialog-key-hints: {len(findings)} dialog button(s) without the shared key hint "
              f"(u2647; mark a real exception with `{EXEMPT} <reason>`)", file=sys.stderr)
        return 1
    print("check-dialog-key-hints: every dialog button shows its key")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
