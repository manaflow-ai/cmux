#!/usr/bin/env python3
"""Refuse a cmux NEXT nightly that could drop people's saved cookies, passwords or cards.

cmux's Chromium encrypts each saved value with one Safe Storage key, named by a 3-byte tag ("v10", "v11"). Chromium
deletes a value it cannot decrypt whenever it has a key of its own, so a build whose Chromium uses another key than
the build before it signs everyone out: #75865 (CEF 159, "v11") and #76493 (back to "v10") each did, on 2026-12-07.
Since #77869 every build re-encrypts, before Chromium starts, every value under a key it knows
(scripts/cmux-next/safe-storage-keys.json, kept equal to CEFSafeStorageKeyTag.swift) to the key its Chromium uses.
That covers any key change between two builds that both know both keys. It cannot cover a key one of them never
heard of, which this check refuses before the nightly builds:

- update (live -> head): every key the live nightly knows, head knows with the same salt; else head's Chromium
  deletes what the live nightly wrote under it.
- rollback (head -> live): the key head's Chromium uses, the live nightly knows with the same salt; else a person who
  goes back to the live nightly loses everything head re-encrypted. Ship a new key in two nightlies: first one that
  knows it (in "keys") while its Chromium still uses the old one, then the Chromium that uses it.
- head's Chromium major is the one whose key choice was read from source ("verified_chromium_major"); a roll to
  another major is refused until someone reads it and updates the key list.

A build from before the key list (no safe-storage-keys.json) re-encrypts nothing and knows only the key its Chromium
uses: "v11" on Chromium 159 or later when Resources/Info.plist does not set CrProductDirName to the bundle's
`<bundle id>/Chromium` (#75865's builds), else "v10".

Usage: safe_storage_keys.py check --head SHA --live SHA [--repo DIR] [--summary FILE]
Exit 0: the update and a rollback keep every value; 1: refused (each reason printed); 2: a file could not be read.
"""

from __future__ import annotations

import argparse
import json
import plistlib
import subprocess
import sys
from dataclasses import dataclass

KEYS_FILE = "scripts/cmux-next/safe-storage-keys.json"
MANIFEST_FILE = "scripts/cmux-next/cef-manifest.json"
INFO_PLIST = "Resources/Info.plist"
PRODUCT_DIR_NAME = "$(PRODUCT_BUNDLE_IDENTIFIER)/Chromium"
# The first Chromium with KeychainKeyProviderUserDataDirProtection, which picks "v11" for a non-default data dir.
USER_DATA_DIR_PROTECTION_MAJOR = 159
LEGACY_SALTS = {"v10": "saltysalt", "v11": "pepper"}


class Unreadable(Exception):
    """A file this check needs is missing or not what it should be."""


@dataclass(frozen=True)
class Build:
    ref: str
    keys: dict[str, str]  # tag -> salt: the keys this build re-encrypts from and can read
    uses: str  # the tag of the key its Chromium encrypts with
    chromium: str
    verified_major: int | None  # None: a build from before the key list
    product_dir_name_set: bool

    @property
    def major(self) -> int:
        return int(self.chromium.split(".")[0])


def show(repo: str, ref: str, path: str) -> bytes | None:
    result = subprocess.run(["git", "-C", repo, "show", f"{ref}:{path}"], capture_output=True)
    return result.stdout if result.returncode == 0 else None


def chromium_uses(major: int, product_dir_name_set: bool, listed: str) -> str:
    """The key Chromium picks for a shipped channel: "v11" when 159+ does not count cmux's root as its default."""
    if major >= USER_DATA_DIR_PROTECTION_MAJOR and not product_dir_name_set:
        return "v11"
    return listed


def describe(repo: str, ref: str) -> Build:
    manifest = show(repo, ref, MANIFEST_FILE)
    plist = show(repo, ref, INFO_PLIST)
    if manifest is None or plist is None:
        raise Unreadable(f"{ref[:12]}: cannot read {MANIFEST_FILE} or {INFO_PLIST}")
    try:
        chromium = str(json.loads(manifest)["chromium"])
        major = int(chromium.split(".")[0])
        product_dir_name_set = plistlib.loads(plist).get("CrProductDirName") == PRODUCT_DIR_NAME
    except (ValueError, KeyError, TypeError, plistlib.InvalidFileException) as error:
        raise Unreadable(f"{ref[:12]}: {MANIFEST_FILE} or {INFO_PLIST} is not readable: {error}") from error
    listed = show(repo, ref, KEYS_FILE)
    if listed is None:
        uses = chromium_uses(major, product_dir_name_set, "v10")
        return Build(ref, {uses: LEGACY_SALTS[uses]}, uses, chromium, None, product_dir_name_set)
    try:
        data = json.loads(listed)
        keys = {str(key["tag"]): str(key["salt"]) for key in data["keys"]}
        shipped = str(data["shipped_key"])
        verified = int(data["verified_chromium_major"])
    except (ValueError, KeyError, TypeError) as error:
        raise Unreadable(f"{ref[:12]}: {KEYS_FILE} is not readable: {error}") from error
    if len(keys) != len(data["keys"]) or shipped not in keys:
        raise Unreadable(f"{ref[:12]}: {KEYS_FILE} repeats a tag, or its shipped_key {shipped} is not in its keys")
    return Build(ref, keys, chromium_uses(major, product_dir_name_set, shipped), chromium, verified, product_dir_name_set)


def problems(head: Build, live: Build) -> list[str]:
    """Each way updating live -> head, or going back head -> live, could drop saved values."""
    found = []
    if head.verified_major is None:
        found.append(f"{head.ref[:12]} has no {KEYS_FILE}: it cannot say which keys it re-encrypts")
    elif head.major != head.verified_major:
        found.append(f"{head.ref[:12]} ships Chromium {head.chromium}, but its key list was checked against Chromium "
                     f"{head.verified_major}: read the new Chromium's keychain_key_provider.mm, browser_process_impl.cc "
                     f"and chrome_paths*.cc, add any new tag and salt, then raise verified_chromium_major")
    if head.uses not in head.keys:
        found.append(f"{head.ref[:12]}'s Chromium uses {head.uses}, which its own key list lacks")
    for tag, salt in sorted(live.keys.items()):
        if head.keys.get(tag) != salt:
            found.append(f"update: the live nightly {live.ref[:12]} has values under {tag} (salt {salt!r}); "
                         f"{head.ref[:12]} " + ("does not know that key" if tag not in head.keys
                                                 else f"gives it salt {head.keys[tag]!r}")
                         + ", so its Chromium deletes them")
    if live.keys.get(head.uses) != head.keys.get(head.uses):
        found.append(f"rollback: {head.ref[:12]}'s Chromium uses {head.uses}, which the live nightly {live.ref[:12]} "
                     f"does not know, so going back to it loses every value {head.ref[:12]} re-encrypted. Ship a "
                     f"nightly that knows {head.uses} (in keys) while its Chromium still uses {live.uses} first")
    return found


def summary(head: Build, live: Build, found: list[str]) -> str:
    def row(name: str, build: Build) -> str:
        keys = ", ".join(sorted(build.keys))
        listed = "yes" if build.verified_major is not None else "no (a build from before the key list)"
        return f"| {name} | `{build.ref[:12]}` | {build.chromium} | {build.uses} | {keys} | {listed} |"

    lines = ["### Saved browser data across this update", "",
             "| Build | Commit | Chromium | Its Chromium uses | Keys it can read | Key list |",
             "| --- | --- | --- | --- | --- | --- |", row("live nightly", live), row("this build", head), ""]
    if found:
        lines += ["**Refused:** this update could drop people's saved cookies, passwords or cards.", ""]
        lines += [f"- {item}" for item in found]
    else:
        lines.append("Kept: updating to this build and going back to the live nightly both keep every saved value.")
    return "\n".join(lines) + "\n"


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    commands = parser.add_subparsers(dest="command", required=True)
    check = commands.add_parser("check")
    check.add_argument("--head", required=True, help="the commit this nightly builds")
    check.add_argument("--live", required=True, help="the commit of the nightly people run now")
    check.add_argument("--repo", default=".")
    check.add_argument("--summary", help="append a Markdown summary here (GITHUB_STEP_SUMMARY)")
    args = parser.parse_args(argv)
    try:
        head, live = describe(args.repo, args.head), describe(args.repo, args.live)
    except Unreadable as error:
        print(f"::error title=Saved browser data check::{error}")
        return 2
    found = problems(head, live)
    text = summary(head, live, found)
    print(text)
    if args.summary:
        with open(args.summary, "a", encoding="utf-8") as out:
            out.write(text)
    for item in found:
        print(f"::error title=This nightly could drop saved cookies or passwords::{item}")
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
