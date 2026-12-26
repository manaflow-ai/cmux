#!/usr/bin/env python3
"""Pin web/public/tui/install-static.sh by its sha256 everywhere cmux shows an install command.

cmuxterm-hq docs/design/linux-signed-packages.md, section 4 ("The installer, step by step") and the
detector in section 8. Leo, 2026-11-09: "Signed packages for anything we ship to Linux hosts (the
daemon on Cloud and SSH machines) instead of curl | sh."

A command cmux shows never pipes a moving URL into sh. It saves the script in a fresh `mktemp -d`
directory, checks it against a sha256 the command carries, and runs only the file it checked:

  app and CLI  https://cmux.com/tui/install-static/<sha256>.sh: an immutable copy of
               install-static.sh, named by its sha256 and never changed or removed (an app built
               with an older pin keeps working). The sha256 is the `install...static...sha256`
               constant in each SITES file.
  README.md    https://raw.githubusercontent.com/manaflow-ai/cmux/<commit>/web/public/tui/install-static.sh
               with its sha256: a pin that does not come from cmux.com. It may name an older commit
               than this tree's script; it must name the script that commit holds.

  install-static-pin.py           check (exit 1, with a next: line, on any difference)
  install-static-pin.py --write   write ARCHIVE/<sha256>.sh for this tree's script and set every SITES
                                  constant to its sha256 (README.md is moved by hand: it names a
                                  pushed commit); refused when the script names a package archive that
                                  is not live or whose key it does not pin
  install-static-pin.py --served  ask the live addresses (cmux-tui-artifacts.yml's publishing step, not a
                                  PR's tests): cmux.com serves every copy in ARCHIVE unchanged, and the
                                  package archive the script names, if any, answers with the pinned key

The check also fails on any doc or app string that offers the bare `curl ... install-static.sh | sh`
(or `install.sh | sh`) for cmux. The bare URL itself keeps working; it is only no longer offered.
"""
import argparse
import hashlib
import os
import re
import subprocess
import sys
import tempfile

ROOT = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
SCRIPT = "web/public/tui/install-static.sh"
ARCHIVE = "web/public/tui/install-static"
README = "README.md"
# Each file holds one `install...static...sha256 = "<64 hex>"` constant: the pin its commands carry.
SITES = (
    "Packages/macOS/CmuxNext/Sources/CmuxNextServer/AddDevice/AddDevicePlatform.swift",
    "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileModel/MachineInvite.swift",
    "cmux-tui/crates/acpmux/src/cli/pairing.rs",
    "web/app/lib/install-static-pin.ts",
)
# The value may sit on the next line (rustfmt wraps a long `const X: &str =`).
PIN = re.compile(r'install_?static_?sha256\b[^"\n]*(?:\n[ \t]*)?"([0-9a-f]*)"', re.IGNORECASE)
README_URL = re.compile(
    r"https://raw\.githubusercontent\.com/manaflow-ai/cmux/([0-9a-f]+)/web/public/tui/install-static\.sh"
    r' -o "\$d/install\.sh" && echo "([0-9a-f]+)  \$d/install\.sh"'
)
# A cmux installer URL (cmux.com or this repository), then a pipe into a shell on the same line,
# optionally behind env assignments: `| sh`, `| CMUX_HOST=1 sh`, `| bash -s -- --server`.
BARE = re.compile(
    r"(?:cmux\.com/tui/|manaflow-ai/cmux/[^\s/]+/web/public/tui/)install(?:-static)?\.sh\b"
    r"[^|\n]*\|\s*(?:[A-Za-z_][A-Za-z0-9_]*=\S*\s+)*(?:ba|z|da)?sh\b"
)
# Where a bare line is a doc or an app string. CI workflows run the live URL on purpose
# (cloud-vm-dogfood.yml's smoke) and are not docs.
SCANNED = re.compile(r"\.(md|swift|rs|ts|tsx|js|mjs|json|sh|py|txt|toml)$")
NOT_SCANNED = (".github/workflows/", "node_modules/")


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def read(rel):
    with open(os.path.join(ROOT, rel), "rb") as f:
        return f.read()


def git(*args, check=True):
    return subprocess.run(["git", "-C", ROOT, *args], check=check, capture_output=True)


def tracked_files():
    out = git("ls-files", "-z").stdout.decode()
    return [p for p in out.split("\0") if p]


def bare_lines(text):
    """(line number, line) of every bare `curl ... | sh` of a cmux installer in `text`."""
    return [(n, line.strip()) for n, line in enumerate(text.splitlines(), 1) if BARE.search(line)]


def readme_pin(text):
    """(commit, sha256) of README.md's pinned command, or None."""
    found = README_URL.findall(text)
    return found[0] if len(found) == 1 else None


def script_at(commit):
    """install-static.sh's bytes at `commit`, fetching the commit when this clone lacks it (CI clones
    are shallow). None when it cannot be read."""
    if git("cat-file", "-e", f"{commit}^{{commit}}", check=False).returncode != 0:
        # --depth only in a clone that is already shallow: in a full clone it writes .git/shallow
        # for every worktree sharing it (tests/test_ci_no_shallow_dev_fetch.py).
        shallow = git("rev-parse", "--is-shallow-repository", check=False).stdout.strip() == b"true"
        git("fetch", "--no-tags", *(["--depth=1"] if shallow else []), "origin", commit, check=False)
    shown = git("show", f"{commit}:{SCRIPT}", check=False)
    return shown.stdout if shown.returncode == 0 else None


SERVED = "https://cmux.com/tui/install-static"
ARCHIVE_URL = "https://files.cmux.com/linux/"
KEYRING_URL = ARCHIVE_URL + "cmux-archive-keyring.gpg"
# What scripts/ci/linux-archive-publish.sh uploads last for its channel: these answer once the whole
# apt and yum repositories are up.
REPOSITORY_URLS = (ARCHIVE_URL + "apt/dists/feat-cmux-next/InRelease",
                   ARCHIVE_URL + "rpm/feat-cmux-next/repodata/repomd.xml")
KEY_PIN = re.compile(r'^archive_key_fingerprint="([0-9A-F]{40})"$', re.MULTILINE)


def fetch(url):
    """The bytes at `url`, or None when it does not answer with them."""
    got = subprocess.run(["curl", "--proto", "=https", "--proto-redir", "=https", "-fsSL", "--retry", "3",
                          "--max-time", "60", url], capture_output=True)
    return got.stdout if got.returncode == 0 else None


def key_fingerprints(keyring):
    """The primary keys' fingerprints in the OpenPGP `keyring`; none when gpg cannot read it."""
    with tempfile.TemporaryDirectory() as home:
        shown = subprocess.run(["gpg", "--batch", "--no-options", "--homedir", home, "--with-colons",
                                "--import-options", "show-only", "--import"], input=keyring, capture_output=True)
    found, primary = [], False
    for row in (line.split(":") for line in shown.stdout.decode(errors="replace").splitlines()):
        if row[0] == "fpr" and primary:
            found.append(row[9])
        primary = row[0] == "pub"
    return found


def archive_errors(script, get=fetch, fingerprints=key_fingerprints):
    """Why `script` may not be handed out for the package archive it names: --system would stop on every
    machine (#85236: the keyring was not there), or would trust any key the address serves."""
    if ARCHIVE_URL not in script:
        return []
    errors = [f"{SCRIPT} names the package archive, and {url} does not answer"
              for url in REPOSITORY_URLS if get(url) is None]
    pinned = KEY_PIN.findall(script)
    if len(pinned) != 1:
        errors.append(f'{SCRIPT} names the package archive and pins no key: archive_key_fingerprint="<40 hex>"')
    keyring = get(KEYRING_URL)
    if keyring is None:
        errors.append(f"{SCRIPT} names the package archive, and {KEYRING_URL} does not answer")
    elif pinned and fingerprints(keyring) != pinned[:1]:
        errors.append(f"{KEYRING_URL} holds the keys {fingerprints(keyring)}, not the pinned {pinned[0]}")
    return errors


def copy_errors(digests, get=fetch):
    """The immutable copies cmux.com does not serve: an app or CLI built with that pin shows a command that
    stops at the download."""
    errors = []
    for digest in digests:
        url = f"{SERVED}/{digest}.sh"
        body = get(url)
        if body is None or sha256(body) != digest:
            errors.append(f"{url} {'does not answer' if body is None else 'is not the script it names'}: "
                          f"add {ARCHIVE}/{digest}.sh to main, which cmux.com is built from")
    return errors


def report(errors):
    for e in errors:
        print(f"install-static-pin: {e}", file=sys.stderr)
    return 1 if errors else 0


def served():
    copies = sorted(name[:-len(".sh")] for name in os.listdir(os.path.join(ROOT, ARCHIVE)))
    bad = report(copy_errors(copies) + archive_errors(read(SCRIPT).decode()))
    if not bad:
        print(f"install-static-pin: cmux.com serves all {len(copies)} copies; the script's addresses answer")
    return bad


def check():
    errors = []
    want = sha256(read(SCRIPT))
    copy = f"{ARCHIVE}/{want}.sh"
    if not os.path.isfile(os.path.join(ROOT, copy)) or read(copy) != read(SCRIPT):
        errors.append(f"{copy} is missing or differs from {SCRIPT}")
    for name in sorted(os.listdir(os.path.join(ROOT, ARCHIVE))):
        got = sha256(read(f"{ARCHIVE}/{name}"))
        if name != f"{got}.sh":
            errors.append(f"{ARCHIVE}/{name}: its sha256 is {got}; a copy is named by its sha256 and never edited")
    for site in SITES:
        pins = PIN.findall(read(site).decode())
        if pins != [want]:
            errors.append(f"{site}: pins {pins or 'nothing'}, not {want} ({SCRIPT})")
    pin = readme_pin(read(README).decode())
    if pin is None:
        errors.append(f"{README}: no single pinned install command naming a commit's {SCRIPT}")
    else:
        commit, digest = pin
        at = script_at(commit) if re.fullmatch(r"[0-9a-f]{40}", commit) else None
        if at is None:
            errors.append(f"{README}: commit {commit} is not a full commit sha with {SCRIPT}")
        elif sha256(at) != digest:
            errors.append(f"{README}: pins {digest} for {commit}, but {SCRIPT} there is {sha256(at)}")
    for rel in tracked_files():
        if not SCANNED.search(rel) or rel.startswith(NOT_SCANNED) or not os.path.isfile(os.path.join(ROOT, rel)):
            continue
        try:
            text = read(rel).decode()
        except UnicodeDecodeError:
            continue
        for n, line in bare_lines(text):
            errors.append(f"{rel}:{n}: offers a bare curl | sh of the cmux installer: {line[:160]}")
    for e in errors:
        print(f"install-static-pin: {e}", file=sys.stderr)
    if errors:
        print("next: run python3 cmux-tui/scripts/install-static-pin.py --write, offer the pinned command "
              "(README.md's form) instead of a bare curl | sh, and commit the result", file=sys.stderr)
        return 1
    print(f"install-static-pin: {SCRIPT} pinned at {want} in {len(SITES)} sites; README.md pin {pin[0][:12]} ok")
    return 0


def write():
    if report(archive_errors(read(SCRIPT).decode())):
        return 1
    data = read(SCRIPT)
    want = sha256(data)
    os.makedirs(os.path.join(ROOT, ARCHIVE), exist_ok=True)
    copy = os.path.join(ROOT, ARCHIVE, f"{want}.sh")
    if not os.path.exists(copy):
        with open(copy, "wb") as f:
            f.write(data)
    for site in SITES:
        text = read(site).decode()
        new, n = PIN.subn(lambda m: m.group(0).replace(f'"{m.group(1)}"', f'"{want}"'), text)
        if n != 1:
            print(f"install-static-pin: {site}: expected one pin constant, found {n}", file=sys.stderr)
            return 1
        if new != text:
            with open(os.path.join(ROOT, site), "w") as f:
                f.write(new)
    print(f"install-static-pin: wrote {ARCHIVE}/{want}.sh and pinned it in {len(SITES)} sites")
    return check()


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--write", action="store_true")
    mode.add_argument("--served", action="store_true")
    args = parser.parse_args()
    return write() if args.write else served() if args.served else check()


if __name__ == "__main__":
    sys.exit(main())
