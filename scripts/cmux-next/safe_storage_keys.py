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

Usage:
  safe_storage_keys.py check --head SHA --live SHA [--repo DIR] [--summary FILE]
  safe_storage_keys.py nightly [--repo DIR]
`nightly` is nightly.yml decide's last step on nightly-next: HEAD_SHA is the commit it builds, the live commit is the
newest cmux:sourceCommit of $NIGHTLY_NEXT_FEED_BASE/<first of $FEEDS> (else $PUBLISHED_SHA), both are fetched
blobless through scripts/ci/nightly-steps/net-retry.sh, then checked; the summary goes to $GITHUB_STEP_SUMMARY. It
fails closed: a commit it cannot find or fetch fails it too. It lives outside scripts/ci/ (a copy of cmux-infra) because
it reads the app's own key list. Why: docs/ci/nightly-workflow-notes/2026-12-09-decide-refuse-an-update-that-drops-saved-data.md
Exit 0: the update and a rollback keep every value; 1: refused (each reason printed), or `nightly` could not tell
which commits to compare; 2: a file could not be read.
"""

from __future__ import annotations

import argparse
import json
import os
import plistlib
import re
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path

KEYS_FILE = "scripts/cmux-next/safe-storage-keys.json"
MANIFEST_FILE = "scripts/cmux-next/cef-manifest.json"
INFO_PLIST = "Resources/Info.plist"
PRODUCT_DIR_NAME = "$(PRODUCT_BUNDLE_IDENTIFIER)/Chromium"
# This checkout's root (scripts/cmux-next/ is two folders down): the nightly's helpers come from it, git data from --repo.
TOOLS = Path(__file__).resolve().parents[2]
SHA = re.compile(r"^[0-9a-f]{40}$")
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
    """PATH at REF, or None when git cannot give it (a blobless fetch reads the blob now: bounded)."""
    try:
        result = subprocess.run(["git", "-C", repo, "show", f"{ref}:{path}"], capture_output=True, timeout=120)
    except subprocess.TimeoutExpired:
        return None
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


def check(repo: str, head_ref: str, live_ref: str, summary_file: str | None) -> int:
    try:
        head, live = describe(repo, head_ref), describe(repo, live_ref)
    except Unreadable as error:
        print(f"::error title=Saved browser data check::{error}")
        return 2
    found = problems(head, live)
    text = summary(head, live, found)
    print(text)
    if summary_file:
        with open(summary_file, "a", encoding="utf-8") as out:
            out.write(text)
    for item in found:
        print(f"::error title=This nightly could drop saved cookies or passwords::{item}")
    return 1 if found else 0


def live_commit(env: dict[str, str]) -> str:
    """The commit of the nightly people run now: the live feed's newest cmux:sourceCommit, else decide's published one."""
    base, feeds = env.get("NIGHTLY_NEXT_FEED_BASE", ""), env.get("FEEDS", "").split()
    if base and feeds:
        try:
            read = subprocess.run([sys.executable, "-I", str(TOOLS / "scripts/ci/nightly_version.py"), "published-source",
                                   "--feed", f"{base.rstrip('/')}/{feeds[0]}"], capture_output=True, text=True,
                                  timeout=90)
            if read.returncode == 0 and SHA.match(read.stdout.strip()):
                return read.stdout.strip()
        except (OSError, subprocess.TimeoutExpired):
            pass
        print("::notice title=Saved browser data check::could not read the live feed's commit; using decide's "
              "published commit")
    return env.get("PUBLISHED_SHA", "")


def nightly(repo: str, env: dict[str, str]) -> int:
    head = env.get("HEAD_SHA", "")
    if not SHA.match(head):
        print(f"::error title=Saved browser data check::decide named no commit to build ({head or 'empty'})")
        return 1
    live = live_commit(env)
    if not SHA.match(live):
        print("::error title=Saved browser data check::cannot tell which nightly people run now (feed unreadable, no "
              "published commit), so cannot tell whether this update keeps their saved cookies and passwords")
        return 1
    # --depth=1 only in a checkout that is already shallow (tests/test_ci_no_shallow_dev_fetch.py). Blobless: the check
    # reads three small files at each commit, fetched on demand.
    shallow = subprocess.run(["git", "-C", repo, "rev-parse", "--is-shallow-repository"], capture_output=True,
                             text=True).stdout.strip() == "true"
    tries = env.get("SAFE_STORAGE_FETCH_TRIES", "").strip()
    fetch = subprocess.run(["bash", str(TOOLS / "scripts/ci/nightly-steps/net-retry.sh"),
                            *(["--tries", tries] if tries else []), "--timeout", "90", "--",
                            "git", "-C", repo, "fetch", "--no-recurse-submodules", "--no-tags", "--quiet",
                            *(["--depth=1"] if shallow else []), "--filter=blob:none", "origin", head, live])
    if fetch.returncode != 0:
        print(f"::error title=Saved browser data check::could not fetch {head} and {live}")
        return 1
    return check(repo, head, live, env.get("GITHUB_STEP_SUMMARY"))


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    commands = parser.add_subparsers(dest="command", required=True)
    check_args = commands.add_parser("check")
    check_args.add_argument("--head", required=True, help="the commit this nightly builds")
    check_args.add_argument("--live", required=True, help="the commit of the nightly people run now")
    check_args.add_argument("--repo", default=".")
    check_args.add_argument("--summary", help="append a Markdown summary here (GITHUB_STEP_SUMMARY)")
    run = commands.add_parser("nightly", help="nightly.yml decide's step: compare HEAD_SHA with the live nightly")
    run.add_argument("--repo", default=".")
    args = parser.parse_args(argv)
    if args.command == "nightly":
        return nightly(args.repo, dict(os.environ))
    return check(args.repo, args.head, args.live, args.summary)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
