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
    base_prefix = base.rstrip(os.sep) + os.sep
    base_prefix_len = len(base_prefix)
    root_prefix = root_norm.rstrip(os.sep) + os.sep
    root_prefix_len = len(root_prefix)
    work = []
    for directory, _, files in os.walk(base):
        for name in sorted(files):
            if not name.endswith(".swift"):
                continue
            path = os.path.join(directory, name)
            relative = path[base_prefix_len:] if path.startswith(base_prefix) else os.path.relpath(path, base)
            if relative.startswith(SWIFT_OWNERS):
                continue
            rel_root = path[root_prefix_len:] if path.startswith(root_prefix) else os.path.relpath(path, root)
            work.append((path, rel_root))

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
    base_prefix = base.rstrip(os.sep) + os.sep
    base_prefix_len = len(base_prefix)
    root_prefix = root_norm.rstrip(os.sep) + os.sep
    root_prefix_len = len(root_prefix)
    for directory, dirnames, files in os.walk(base):
        dirnames[:] = [d for d in dirnames if d != "node_modules"]
        if "node_modules" in directory:
            continue
        for name in sorted(files):
            if not name.endswith(".tsx") or name.endswith((".test.tsx", ".gallery.tsx")):
                continue
            path = os.path.join(directory, name)
            relative = path[base_prefix_len:] if path.startswith(base_prefix) else os.path.relpath(path, base)
            if relative in WEB_OWNERS:
                continue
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
