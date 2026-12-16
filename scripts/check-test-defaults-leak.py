#!/usr/bin/env python3
"""Fail when a Swift test makes a `UserDefaults` suite nothing removes.

`UserDefaults(suiteName:)` writes `~/Library/Preferences/<name>.plist` on the first write and
nothing deletes it, so each test run leaks a plist per suite (122,000 of them, 0.5 GiB, on one
signing Mac, 2026-12-16). A test makes its suite with `UserDefaults(testSuiteName:)` instead
(Packages/macOS/CmuxNext/Tests/CmuxNextTestSupport/TestDefaults.swift, or the per-target copy
`TestDefaults.swift` in packages that cannot import it), which removes the suite's domain and
plist when the test process exits.

    python3 scripts/check-test-defaults-leak.py            # check the tracked tree
    python3 scripts/check-test-defaults-leak.py --self-test
"""
import re
import subprocess
import sys

RAW = re.compile(r"\bUserDefaults\s*\(\s*suiteName\s*:")
HELPER = "TestDefaults.swift"


def is_test_file(path):
    parts = path.split("/")
    return path.endswith(".swift") and ("Tests" in parts or any(p.endswith("Tests") for p in parts[:-1]))


def violations(files):
    out = []
    for path, text in files:
        # cmuxUITests use the app under test's own named domain on purpose; it is not a scratch suite.
        if not is_test_file(path) or path.endswith("/" + HELPER) or path.startswith("cmuxUITests/"):
            continue
        for n, line in enumerate(text.split("\n"), 1):
            code = line.split("//", 1)[0]
            if RAW.search(code):
                out.append(f"{path}:{n}: UserDefaults(suiteName:) in a test leaves its plist in ~/Library/Preferences; use UserDefaults(testSuiteName:)")
    return out


def tracked():
    names = subprocess.check_output(["git", "ls-files", "*.swift"], text=True).split("\n")
    for name in names:
        if name and is_test_file(name):
            try:
                yield name, open(name, encoding="utf-8").read()
            except OSError:
                pass


def self_test():
    bad = [("Packages/X/Tests/XTests/A.swift", 'let d = UserDefaults(suiteName: "a")!\n')]
    ok = [
        ("Packages/X/Tests/XTests/A.swift", 'let d = UserDefaults(testSuiteName: "a")!\n// UserDefaults(suiteName: "x")\n'),
        ("Packages/X/Tests/XTests/TestDefaults.swift", "self.init(suiteName: n); UserDefaults(suiteName: n)\n"),
        ("Packages/X/Sources/X/B.swift", 'UserDefaults(suiteName: "group.x")\n'),
        ("cmuxUITests/U.swift", 'UserDefaults(suiteName: "com.cmuxterm.app.debug")\n'),
    ]
    assert len(violations(bad)) == 1
    assert violations(ok) == []
    print("ok")


def main():
    if "--self-test" in sys.argv:
        self_test()
        return 0
    found = violations(tracked())
    for line in found:
        print(line)
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main())
