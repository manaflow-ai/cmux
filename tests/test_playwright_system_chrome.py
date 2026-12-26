#!/usr/bin/env python3
"""Playwright's Chromium runs as the system Google Chrome, never Playwright's bundled build.

Every Playwright release up to 1.64.1 bundles a Chromium older than 156.0.8078.73 (1.62.1, the one
webviews pins, bundles 151.0.7922.34), so it lacks the fixes for CVE-2026-118306, -118331, -118348
and -118344, and Playwright turns the Chromium sandbox off by default. Until a Playwright release
bundles 156.0.8078.73 or later, tests, benches and scripts launch Chromium with channel "chrome"
(the installed, auto-updating Google Chrome) and no workflow or script downloads the bundled one.
"""

import pathlib
import re
import subprocess
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]

# A launch of Playwright's Chromium: chromium.launch(...) or chromium.launchPersistentContext(...).
LAUNCH = re.compile(r"chromium\s*\.\s*(launch|launchPersistentContext)\s*\(")
# A launch through an engine picked at run time: browserTypes[engine].launch(...), engine.launch(...).
DYNAMIC_LAUNCH = re.compile(r"(\]|\bengine)\s*\.\s*launch\s*\(")
# `playwright install` naming the bundled chromium (or its headless shell) engine.
INSTALL_CHROMIUM = re.compile(r"playwright\s+install\b[^\n]*?\bchromium(-headless-shell)?\b")
# webviews/test/support/systemChrome.ts's useSystemChrome, imported under its own name or `useSystemChrome as NAME`.
WRAPPER_IMPORT = re.compile(r"\buseSystemChrome\s+as\s+(\w+)")
# `import { ..., chromium, ... } from "./x"`: a browser type from a repository module, not from "playwright".
LOCAL_CHROMIUM_IMPORT = re.compile(r"import\s*\{[^}]*\bchromium\b[^}]*\}\s*from\s*\"(\.{1,2}/[^\"]+)\"")
# The one module benches take `chromium` from (cmux#70812): it applies useSystemChrome to playwright's chromium.
BENCH_BROWSERS = "webviews/bench/browsers.ts"


def tracked(*pathspecs: str) -> list[pathlib.Path]:
    out = subprocess.run(
        ["git", "ls-files", "-z", "--", *pathspecs], cwd=ROOT, check=True, capture_output=True, text=True
    ).stdout
    return [ROOT / p for p in out.split("\0") if p and "node_modules/" not in p and (ROOT / p).is_file()]


def call_args(text: str, open_paren: int) -> str:
    """The text between a call's parentheses (balanced, string contents ignored only roughly)."""
    depth = 0
    for i in range(open_paren, len(text)):
        if text[i] == "(":
            depth += 1
        elif text[i] == ")":
            depth -= 1
            if depth == 0:
                return text[open_paren + 1 : i]
    return text[open_paren + 1 :]


def wraps_chromium(text: str) -> bool:
    """Whether TEXT applies useSystemChrome to playwright's `chromium` (any import name of the helper), so every
    later launch of it gets channel "chrome" or the patched headless shell (test/support/systemChrome.ts)."""
    names = {"useSystemChrome", *WRAPPER_IMPORT.findall(text)}
    return any(re.search(rf"(?<![\w.]){re.escape(name)}\s*\(\s*(?:\w+\.)?chromium\s*[,)]", text) for name in names)


def system_chrome_modules() -> set[str]:
    """The repository modules that export a `chromium` they wrapped with useSystemChrome."""
    found = set()
    for path in tracked("*.ts", "*.mjs", "*.js"):
        text = path.read_text(errors="replace")
        if wraps_chromium(text) and re.search(r"export\s*\{[^}]*\bchromium\b", text):
            found.add(path.relative_to(ROOT).as_posix())
    return found


def imports_wrapped_chromium(path: pathlib.Path, text: str, wrapped: set[str]) -> bool:
    for spec in LOCAL_CHROMIUM_IMPORT.findall(text):
        target = (path.parent / spec).resolve()
        for candidate in (target, *(target.with_name(target.name + ext) for ext in (".ts", ".mjs", ".js"))):
            if candidate.is_file() and candidate.relative_to(ROOT).as_posix() in wrapped:
                return True
    return False


class SystemChromeTests(unittest.TestCase):
    def test_no_bundled_chromium_install(self):
        offenders = []
        for path in tracked(".github", "scripts", "webviews/scripts", "webviews/package.json", "tests", "web/package.json"):
            if path.suffix not in {".yml", ".yaml", ".sh", ".ts", ".mjs", ".js", ".json", ".md", ".py"}:
                continue
            if path.name == pathlib.Path(__file__).name:
                continue
            for n, line in enumerate(path.read_text(errors="replace").splitlines(), 1):
                if INSTALL_CHROMIUM.search(line):
                    offenders.append(f"{path.relative_to(ROOT)}:{n}: {line.strip()}")
        self.assertEqual(offenders, [], "install `chrome` (system Google Chrome), not Playwright's chromium")

    def test_launches_outside_preload_name_system_chrome(self):
        offenders = []
        wrapped = system_chrome_modules()
        for path in tracked("*.ts", "*.tsx", "*.mjs", "*.js", "*.yml"):
            rel = path.relative_to(ROOT).as_posix()
            # webviews' bun tests get channel "chrome" from test/preload.ts (useSystemChrome).
            if rel.startswith("webviews/test/"):
                continue
            text = path.read_text(errors="replace")
            # A file that wraps playwright's chromium with useSystemChrome, or takes `chromium` from a module that
            # did (webviews/bench/browsers.ts, cmux#70812), launches system Chrome without naming the channel.
            if wraps_chromium(text) or imports_wrapped_chromium(path, text, wrapped):
                continue
            for m in [*LAUNCH.finditer(text), *DYNAMIC_LAUNCH.finditer(text)]:
                args = call_args(text, m.end() - 1)
                if "channel" not in args and "executablePath" not in args:
                    line = text.count("\n", 0, m.start()) + 1
                    offenders.append(f"{rel}:{line}")
        self.assertEqual(offenders, [], 'pass channel: "chrome" to every Chromium launch')

    def test_webviews_preload_defaults_chromium_to_system_chrome(self):
        preload = (ROOT / "webviews/test/preload.ts").read_text()
        self.assertIn("useSystemChrome", preload)
        helper = (ROOT / "webviews/test/support/systemChrome.ts").read_text()
        self.assertIn('channel: "chrome"', helper)

    def test_bench_browsers_wrap_chromium_with_system_chrome(self):
        """Benches launch `chromium` from bench/browsers.ts without a channel, so that module must wrap it."""
        self.assertIn(BENCH_BROWSERS, system_chrome_modules())
        text = (ROOT / BENCH_BROWSERS).read_text()
        self.assertIn('import { chromium, webkit } from "playwright";', text)
        self.assertRegex(text, r"useSystemChrome as (\w+)[^\n]*\n(?:.*\n)*?\1\(chromium\);")

    def test_web_playwright_configs_use_system_chrome(self):
        for config in tracked("web/playwright*.config.ts"):
            self.assertRegex(config.read_text(), r"channel:\s*\"chrome\"", config.name)


if __name__ == "__main__":
    unittest.main()
