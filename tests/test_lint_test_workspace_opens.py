#!/usr/bin/env python3
"""scripts/lint-test-workspace-opens.py: a test's real NSWorkspace open is caught; injected openers pass."""
import importlib.util
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location("lint", ROOT / "scripts" / "lint-test-workspace-opens.py")
lint = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lint)

caught = [
    'NSWorkspace.shared.open(URL(string: "vscode://auth?code=1")!)',
    "NSWorkspace.shared.openInBackground(url)",
    "_ = NSWorkspace.shared.openInForeground(url)",
    "NSWorkspace.shared.open([file], withApplicationAt: app, configuration: .init())",
    "NSWorkspace.shared.activateFileViewerSelecting([url])",
]
passed = [
    'let apps = BrowserExternalApps(defaults: d, opener: { opened.append($0) })',
    "// NSWorkspace.shared.open(url) is what the app would call",
    "NSWorkspace.shared.openInBackground(url) // test-open-allow: proves the test-process refusal",
    'let app = NSWorkspace.shared.urlForApplication(toOpen: URL(string: "vscode://x")!)',
]
failed = 0
for line in caught:
    if not lint.hits_in(line):
        print(f"FAIL: not caught: {line}"); failed += 1
for line in passed:
    if lint.hits_in(line):
        print(f"FAIL: caught: {line}"); failed += 1
print("ok" if not failed else f"{failed} failed")
sys.exit(1 if failed else 0)
