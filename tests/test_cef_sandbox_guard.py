#!/usr/bin/env python3
"""Every cmux CEF host keeps Chromium's sandbox on, the way Chrome does.

docs/security/chrome-parity.md (cmuxterm-hq) found the remote browser host
(cmux-tui/crates/cmux-remote-browser-host/csrc/rb_shim.mm) starting Chromium
with `settings.no_sandbox = true`, its helper
(Packages/macOS/CmuxNext/CEFShim/src/rb_host_helper_main.mm) entering no
sandbox, and its switches bypassing cmux_shim::ApplySwitches
(Packages/macOS/CmuxNext/CEFShim/src/command_line_apply.h). A compromised
renderer in that host was a full user-level process. This test fails any CEF
source in the tree that does one of these again:

- sets `no_sandbox` to anything but false;
- calls CefInitialize without setting `no_sandbox = false` itself;
- runs a Chromium subprocess (CefExecuteProcess) without first entering
  CefScopedSandboxContext, before the framework loads;
- puts a switch on Chromium's command line directly instead of through
  ApplySwitches, which drops every sandbox-weakening switch.

A CEF source is any tracked C, C++ or Objective-C++ file that includes a CEF
header, so a new host is covered without a change here.
"""
import re
import subprocess
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
# The hosts this guard was written for; any other CEF source is found by scan.
KNOWN_HOSTS = [
    "cmux-tui/crates/cmux-remote-browser-host/csrc/rb_shim.mm",
    "Packages/macOS/CmuxNext/CEFShim/src/rb_host_helper_main.mm",
    "Packages/macOS/CmuxNext/CEFShim/src/helper_main.mm",
    "Packages/macOS/CmuxNext/CEFShim/src/browser_host_main.mm",
    "Packages/macOS/CmuxNext/CEFShim/src/shim_process.mm",
]
# Where the CEF hosts live today (named so a change there selects this test;
# the scan still covers the whole tree).
HOST_DIRS = [
    "Packages/macOS/CmuxNext/CEFShim/src",
    "cmux-tui/crates/cmux-remote-browser-host/csrc",
]
# The one place that may append switches: it filters them first.
# cmux-remote-browser-host keeps a byte-identical copy inside its crate so
# sparse-checkout publish builds and crate_tree hashes include every input.
SWITCH_WRITER = "Packages/macOS/CmuxNext/CEFShim/src/command_line_apply.h"
RBH_SWITCH_WRITER = "cmux-tui/crates/cmux-remote-browser-host/csrc/command_line_apply.h"
SWITCH_WRITERS = (SWITCH_WRITER, RBH_SWITCH_WRITER)
SUFFIXES = (".mm", ".cc", ".cpp", ".h", ".m", ".c")
CEF_INCLUDE = re.compile(r'#\s*include\s+"include/(cef_|capi/cef_|wrapper/cef_|internal/cef_)')


def strip_comments(text):
    """Strip C/C++ comments and blank string/char literal bodies, preserving line count."""
    out = []
    i = 0
    n = len(text)
    while i < n:
        c = text[i]
        if text.startswith("//", i):
            j = text.find("\n", i)
            i = n if j < 0 else j
        elif text.startswith("/*", i):
            j = text.find("*/", i + 2)
            j = n if j < 0 else j + 2
            out.append("\n" * text.count("\n", i, j))
            i = j
        elif c == "R" and i + 1 < n and text[i + 1] == '"':
            # C++ raw string literal: R"delim(...)delim"
            open_paren = text.find("(", i + 2)
            if open_paren >= 0 and "\n" not in text[i + 2 : open_paren] and ")" not in text[i + 2 : open_paren]:
                delim = text[i + 2 : open_paren]
                end_seq = ")" + delim + '"'
                end = text.find(end_seq, open_paren + 1)
                j = n if end < 0 else end + len(end_seq)
                out.append('""' + "\n" * text.count("\n", i, j))
                i = j
                continue
            out.append(c)
            i += 1
        elif c == '"':
            j = i + 1
            while j < n and text[j] != '"':
                j += 2 if text[j] == "\\" and j + 1 < n else 1
            end = min(j + 1, n)
            out.append('""' + "\n" * text.count("\n", i, end))
            i = end
        elif c == "'":
            j = i + 1
            while j < n and text[j] != "'":
                j += 2 if text[j] == "\\" and j + 1 < n else 1
            end = min(j + 1, n)
            out.append("''" + "\n" * text.count("\n", i, end))
            i = end
        else:
            out.append(c)
            i += 1
    return "".join(out)


def line_of(text, index):
    return text.count("\n", 0, index) + 1


def problems(path, text):
    """What `text` (a CEF source at repo path `path`) does to the sandbox."""
    code = strip_comments(text)
    out = []
    for m in re.finditer(r"\bno_sandbox\s*=\s*([^;]+);", code):
        if m.group(1).strip() not in ("false", "0"):
            out.append(f"{path}:{line_of(code, m.start())}: no_sandbox = {m.group(1).strip()} turns Chromium's sandbox off")
    for m in re.finditer(r"\bCefInitialize\s*\(", code):
        if not re.search(r"\bno_sandbox\s*=\s*(false|0)\s*;", code[: m.start()]):
            out.append(f"{path}:{line_of(code, m.start())}: CefInitialize without settings.no_sandbox = false set before it")
    for m in re.finditer(r"\b(?:CefExecuteProcess|cef_execute_process)\s*\(", code):
        before = code[: m.start()]
        init = [i.start() for i in re.finditer(r"\b\w+\s*\.\s*Initialize\s*\(\s*\w+\s*,\s*\w+\s*\)", before)]
        context = re.search(r"\bCefScopedSandboxContext\s+(\w+)\s*;", before)
        entered = context and any(
            re.match(rf"{re.escape(context.group(1))}\s*\.\s*Initialize", code[i:]) for i in init
        )
        if not entered:
            out.append(f"{path}:{line_of(code, m.start())}: a Chromium subprocess (CefExecuteProcess) with no CefScopedSandboxContext entered first")
            continue
        enter = min(i for i in init if re.match(rf"{re.escape(context.group(1))}\s*\.", code[i:]))
        for load in re.finditer(r"\bLoadInHelper\s*\(", before):
            if load.start() < enter:
                out.append(f"{path}:{line_of(code, load.start())}: the framework loads before the sandbox context is entered")
    if path not in SWITCH_WRITERS:
        for m in re.finditer(r"\b(AppendSwitch|AppendSwitchWithValue)\s*\(", code):
            out.append(f"{path}:{line_of(code, m.start())}: {m.group(1)} outside cmux_shim::ApplySwitches skips the sandbox-weakening filter")
    return out


def cef_sources():
    listed = subprocess.run(
        ["git", "-C", str(ROOT), "ls-files", "-z", "--", *[f"*{s}" for s in SUFFIXES]],
        check=True,
        capture_output=True,
    ).stdout.decode()
    for rel in sorted(filter(None, listed.split("\0"))):
        if rel.startswith(("ghostty/", "ghostty-next/", "vendor/", "homebrew-cmux/")):
            continue
        path = ROOT / rel
        try:
            text = path.read_text(encoding="utf-8", errors="replace")
        except OSError:
            continue
        if CEF_INCLUDE.search(text) or rel in KNOWN_HOSTS:
            yield rel, text


class CefSandboxGuardTest(unittest.TestCase):
    def test_every_cef_host_in_the_tree_keeps_the_sandbox(self):
        found = dict(cef_sources())
        for host in KNOWN_HOSTS:
            self.assertIn(host, found, f"{host} moved: update KNOWN_HOSTS")
        for d in HOST_DIRS:
            self.assertTrue((ROOT / d).is_dir(), f"{d} moved: update HOST_DIRS")
            for f in sorted((ROOT / d).rglob("*")):
                rel = f.relative_to(ROOT).as_posix()
                if f.suffix in SUFFIXES and CEF_INCLUDE.search(f.read_text(errors="replace")):
                    self.assertIn(rel, found, f"{rel} is a CEF source the scan missed")
        bad = [p for rel, text in found.items() for p in problems(rel, text)]
        self.assertEqual(bad, [], "Chromium sandbox off or bypassed:\n" + "\n".join(bad))

    def test_remote_browser_host_switch_headers_stay_byte_identical(self):
        for name in ("command_line_apply.h", "command_line_switches.h"):
            canonical = (ROOT / "Packages/macOS/CmuxNext/CEFShim/src" / name).read_bytes()
            vendored = (ROOT / "cmux-tui/crates/cmux-remote-browser-host/csrc" / name).read_bytes()
            self.assertEqual(
                vendored,
                canonical,
                f"cmux-remote-browser-host/csrc/{name} drifted from CEFShim/src/{name}",
            )

    def test_the_rules_catch_each_way_to_turn_the_sandbox_off(self):
        host = "x/host.mm"
        cases = {
            "no_sandbox true": "CefSettings s; s.no_sandbox = true; CefInitialize(a, s, app, nullptr);",
            "no_sandbox 1": "CefSettings s; s.no_sandbox = 1; CefInitialize(a, s, app, nullptr);",
            "no explicit false": "CefSettings s; CefInitialize(a, s, app, nullptr);",
            "helper without context": "CefScopedLibraryLoader l; l.LoadInHelper(); return CefExecuteProcess(a, nullptr, nullptr);",
            "c api helper without context": "CefScopedLibraryLoader l; l.LoadInHelper(); return cef_execute_process(&a, nullptr, nullptr);",
            "context never entered": "CefScopedSandboxContext c; l.LoadInHelper(); return CefExecuteProcess(a, nullptr, nullptr);",
            "framework first": "CefScopedLibraryLoader l; l.LoadInHelper(); CefScopedSandboxContext c; c.Initialize(argc, argv); return CefExecuteProcess(a, nullptr, nullptr);",
            "c api framework first": "CefScopedLibraryLoader l; l.LoadInHelper(); CefScopedSandboxContext c; c.Initialize(argc, argv); return cef_execute_process(&a, nullptr, nullptr);",
            "raw switch": 'void F(CefRefPtr<CefCommandLine> c) { c->AppendSwitch("no-sandbox"); }',
        }
        for name, code in cases.items():
            with self.subTest(name):
                self.assertTrue(problems(host, code), f"{name} was not caught")

    def test_the_sandboxed_shapes_pass(self):
        helper = (
            "int main(int argc, char* argv[]) {\n"
            "  CefScopedSandboxContext sandbox_context;\n"
            "  if (!sandbox_context.Initialize(argc, argv)) return 1;\n"
            "  CefScopedLibraryLoader l;\n  if (!l.LoadInHelper()) return 1;\n"
            "  return CefExecuteProcess(a, app, nullptr);\n}\n"
        )
        browser = (
            "// settings.no_sandbox = true; in a comment is fine\n"
            "CefSettings s; s.no_sandbox = false; CefInitialize(a, s, app, nullptr);\n"
            "ApplySwitches(command_line, {\"no-first-run\"});\n"
        )
        self.assertEqual(problems("x/helper.mm", helper), [])
        capi_helper = (
            "int main(int argc, char* argv[]) {\n"
            "  CefScopedSandboxContext sandbox_context;\n"
            "  if (!sandbox_context.Initialize(argc, argv)) return 1;\n"
            "  CefScopedLibraryLoader l;\n  if (!l.LoadInHelper()) return 1;\n"
            "  return cef_execute_process(&a, nullptr, nullptr);\n}\n"
        )
        self.assertEqual(problems("x/capi_helper.mm", capi_helper), [])
        # String/char literals mentioning forbidden identifiers must not false-positive.
        literals = (
            "char q = '\"';\n"
            'const char* log = "AppendSwitch(no-sandbox) CefInitialize()";\n'
            'const char* raw = R"doc(no_sandbox = true; AppendSwitch("x");)doc";\n'
        )
        self.assertEqual(problems("x/literals.mm", literals), [])
        self.assertEqual(problems("x/browser.mm", browser), [])
        self.assertEqual(problems(SWITCH_WRITER, 'c->AppendSwitch(s.name);'), [])


if __name__ == "__main__":
    sys.exit(unittest.main())
