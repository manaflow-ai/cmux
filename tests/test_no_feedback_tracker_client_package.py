#!/usr/bin/env python3
"""No dependency may pull in the feedback tracker vendor's client package.

cmux.com calls the feedback tracker's HTTP endpoint with plain fetch
(web/app/api/feedback/feedbackTracker.ts). This fails when any tracked package
manifest or lockfile (npm, bun, pnpm, yarn, Cargo, SwiftPM, Python, Go, .npmrc)
names the vendor: as an npm scope, a package or crate name, an alias target, a
registry line or a hyphenated or underscored name that starts with it.

The banned names are SHA-256 hashes so this public repository does not name
the vendor; HQ's private notes list them.
"""

from __future__ import annotations

import hashlib
import re
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]

BANNED_NAME_HASHES = frozenset({
    "367d81fa7c403d0fb214dafa348154f77c79088fe2088e6e08ce58954ac45d49",
})

MANIFEST_SPECS = [
    "*package.json", "*package-lock.json", "*bun.lock", "*bun.lockb", "*pnpm-lock.yaml",
    "*yarn.lock", "*.npmrc", "*Cargo.toml", "*Cargo.lock", "*Package.swift",
    "*Package.resolved", "*pyproject.toml", "*requirements*.txt", "*uv.lock", "*go.mod",
    "*go.sum",
]

# Anything but letters, digits, `-`, `_` and `~` ends a name: `.`, `:`, `/`, `@`,
# quotes and spaces split `@v/x`, `npm:v@1`, `dependencies.v`, `v.workspace`.
SEPARATOR = re.compile(r"[^a-z0-9_~-]+")


def names_in(text: str) -> set[str]:
    """Every name-like token in text, and the first part of each hyphenated one."""
    names: set[str] = set()
    for token in SEPARATOR.split(text.lower()):
        if not token:
            continue
        names.add(token)
        names.add(re.split(r"[-_]", token, maxsplit=1)[0])
    return names


def sha256(name: str) -> str:
    return hashlib.sha256(name.encode()).hexdigest()


def banned_in(text: str, banned: frozenset[str]) -> list[str]:
    return sorted(name for name in names_in(text) if sha256(name) in banned)


class NoFeedbackTrackerClientPackage(unittest.TestCase):
    def test_scanner_finds_every_manifest_form(self) -> None:
        banned = frozenset({sha256("vendorx")})
        hits = [
            '{"dependencies":{"@vendorx/feedback":"^0.3.0"}}',
            '"@vendorx/feedback@0.3.0": {}',
            '["@vendorx/feedback@0.3.0", "", {}]',
            '"node_modules/@vendorx/feedback": {"version": "0.3.0"}',
            "/@vendorx/feedback@0.3.0:\n  resolution: {}",
            '{"fb": "npm:vendorx@0.3.0"}',
            '{"fb": "github:vendorx/feedback"}',
            "https://registry.npmjs.org/vendorx/-/vendorx-0.3.0.tgz",
            "vendorx-feedback@^1.0.0:\n",
            '[[package]]\nname = "vendorx"',
            "[dependencies.vendorx]\nversion = \"0.3\"",
            "vendorx.workspace = true",
            'vendorx_feedback = "0.3"',
            "@vendorx:registry=https://npm.example",
            '.package(url: "https://github.com/vendorx/feedback-swift", from: "1.0.0")',
        ]
        for text in hits:
            with self.subTest(text=text):
                self.assertEqual(banned_in(text, banned), ["vendorx"])
        for text in ['{"dependencies":{"zod":"^4"}}', '"vendorxyz": "1"', "notvendorx = 1"]:
            with self.subTest(text=text):
                self.assertEqual(banned_in(text, banned), [])

    def test_no_tracked_manifest_names_it(self) -> None:
        listed = subprocess.run(
            ["git", "ls-files", "-z", "--", *MANIFEST_SPECS],
            cwd=ROOT, check=True, capture_output=True,
        ).stdout.decode()
        files = [name for name in listed.split("\0") if name]
        self.assertTrue(any(name.endswith("package.json") for name in files), files[:5])
        hits = []
        for name in files:
            path = ROOT / name
            if not path.is_file():
                continue
            # latin-1 reads any bytes, so a binary lockfile's names still show.
            text = path.read_bytes().decode("latin-1")
            hits += [f"{name}: {hit}" for hit in banned_in(text, BANNED_NAME_HASHES)]
        self.assertEqual(hits, [])


if __name__ == "__main__":
    unittest.main()
