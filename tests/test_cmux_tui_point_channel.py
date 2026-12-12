#!/usr/bin/env python3
"""The feat-cmux-next channel pointer only moves forward, and fails closed.

Linux hosts follow cmux-tui/channels/feat-cmux-next.json by themselves
(`acpmux host self-update`), so a pointer that moves back downgrades every one
of them. The review of #24232 reproduced two ways it did: two feat-cmux-next
pushes ran scripts/ci/cmux-tui-point-channel.sh at once and the older one wrote
last, and a compare that failed (an API error) gave an empty status, which the
script took as "not behind". The pointer now moves only when the compare says
"ahead" (or there is no pointer yet), and its write is a compare-and-swap on
the bytes that were compared, read again when another run wrote first.

This runs the real script with a fake curl (files.cmux.com and the compare
API) and a fake upload-r2-object.py beside it that keeps the object in a file.
"""

import hashlib
import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
from datetime import datetime
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCRIPT = os.path.join(ROOT, "scripts", "ci", "cmux-tui-point-channel.sh")
FAILURES = []

KEY = "0123456789abcdef0123456789abcdef01234567"
# The branch's commits, oldest first: the fake compare answers from this order.
OLDER, OLD, SHA, NEWER = ("a" * 40, "b" * 40, "c" * 40, "d" * 40)
ORDER = [OLDER, OLD, SHA, NEWER]


def _check(ok, message):
    if not ok:
        FAILURES.append(message)


# files.cmux.com and GitHub's compare API. The channel object is $STATE/object
# (absent: 404); FAKE_READ_CODE overrides its status, FAKE_COMPARE=fail makes
# the compare fail and FAKE_COMPARE=junk answer something that is not JSON.
FAKE_CURL = r"""#!/usr/bin/env python3
import json, os, sys
args = sys.argv[1:]
url = next(a for a in args if a.startswith("http")).split("?")[0]
state = os.environ["STATE"]
open(os.path.join(state, "curl.log"), "a").write(url + "\n")
out = args[args.index("-o") + 1] if "-o" in args else None
if "/compare/" in url:
    mode = os.environ.get("FAKE_COMPARE", "")
    if mode == "fail":
        sys.exit(22)
    if mode == "junk":
        print("<html>rate limited</html>")
        sys.exit(0)
    base, head = url.rsplit("/", 1)[1].split("...")
    order = os.environ["FAKE_ORDER"].split(",")
    if base not in order:
        status = "diverged"
    else:
        a, b = order.index(base), order.index(head)
        status = "ahead" if b > a else "behind" if b < a else "identical"
    print(json.dumps({"status": status}))
    sys.exit(0)
name = url.rsplit("/", 1)[1]
if name == "daemon-tests.json":
    sys.exit(0 if os.environ.get("FAKE_MARKER", "1") == "1" else 22)
if name == "completion.json":
    # FAKE_PUBLISHED=0: the tree is daemon-tested but not published yet (404, curl exit 0 without -f);
    # FAKE_PUBLISHED=fail: the read itself fails.
    published = os.environ.get("FAKE_PUBLISHED", "1")
    if published == "fail":
        sys.exit(28)
    if published == "0":
        sys.stdout.write("404")
        sys.exit(0 if "-f" not in args and "-fsSL" not in args else 22)
    key = url.split("/tree/")[1].split("/")[0]
    body = json.dumps({"key": key, "binaries": {
        "cmux-tui-acpmux-x86_64-unknown-linux-musl": "1" * 64,
        "cmux-tui-acpmux-aarch64-unknown-linux-musl": "2" * 64,
        "cmux-tui-x86_64-unknown-linux-musl": "3" * 64,
        "cmux-tui-rd-x86_64-unknown-linux-gnu": "6" * 64,
        "cmux-tui-rd-notices-x86_64-unknown-linux-gnu.md": "7" * 64,
    }})
    open(out, "w").write(body)
    if "-w" in args:
        sys.stdout.write("200")
    sys.exit(0)
if name == "completion-windows.json":
    windows = os.environ.get("FAKE_WINDOWS", "1")
    if windows not in ("1", "daemon"):
        sys.exit(22)
    key = url.split("/tree/")[1].split("/")[0]
    binaries = {"cmux-tui-x86_64-pc-windows-gnu.exe": "5" * 64}
    if windows == "1":
        binaries["cmux-tui-acpmux-x86_64-pc-windows-gnu.exe"] = "4" * 64
    body = json.dumps({"key": key, "binaries": binaries})
    open(out, "w").write(body)
    sys.exit(0)
if url.endswith(f"/channels/{os.environ.get('CHANNEL', 'feat-cmux-next')}.signed.json"):
    path = os.path.join(state, "signed")
    code = os.environ.get("FAKE_SIGNED_READ_CODE") or ("200" if os.path.exists(path) else "404")
    if code == "200":
        open(out, "wb").write(open(path, "rb").read())
    sys.stdout.write(code)
    sys.exit(0)
if url.endswith(f"/channels/{os.environ.get('CHANNEL', 'feat-cmux-next')}.json"):
    path = os.path.join(state, "object")
    code = os.environ.get("FAKE_READ_CODE") or ("200" if os.path.exists(path) else "404")
    if code == "200":
        open(out, "wb").write(open(path, "rb").read())
    sys.stdout.write(code)
    sys.exit(0)
sys.exit(22)
"""

# upload-r2-object.py's compare-and-swap, on $STATE/object. $STATE/race, when
# there, is another run's write that lands right before this one's (once).
FAKE_UPLOAD = r"""#!/usr/bin/env python3
import argparse, hashlib, os, sys
p = argparse.ArgumentParser()
for flag in ("--file", "--endpoint-url", "--bucket", "--key", "--cache-control", "--content-type", "--replace-sha256"):
    p.add_argument(flag)
p.add_argument("--write-once", action="store_true")
p.add_argument("--conflict-exit-code", type=int, default=1)
a = p.parse_args()
state = os.environ["STATE"]
is_signed = a.key.endswith(".signed.json")
path = os.path.join(state, "signed" if is_signed else "object")
race = os.path.join(state, "race")
mode = "write-once" if a.write_once else "replace" if a.replace_sha256 else "plain"
open(os.path.join(state, "upload.log"), "a").write(f"{mode} {a.key}\n")
if not is_signed and os.path.exists(race):
    os.replace(race, path)
body = open(a.file, "rb").read()
current = open(path, "rb").read() if os.path.exists(path) else None
if a.write_once and current is not None and current != body:
    sys.exit(a.conflict_exit_code)
if a.replace_sha256 and (current is None or hashlib.sha256(current).hexdigest() != a.replace_sha256):
    sys.exit(a.conflict_exit_code)
if mode == "plain":
    sys.exit(9)
open(path, "wb").write(body)
"""


def pointer(commit, key=KEY):
    return json.dumps({"key": key, "commit": commit, "binaries": {}}, indent=2, sort_keys=True)


def run(current=None, race=None, channel="feat-cmux-next", current_signed=None, **env):
    """The script for SHA with the channel at `current` (text, or None for no
    file); its exit, output, the channel afterwards and the uploads."""
    with tempfile.TemporaryDirectory() as tmp:
        ci, bin_dir, state = (os.path.join(tmp, d) for d in ("ci", "bin", "state"))
        for d in (ci, bin_dir, state):
            os.makedirs(d)
        script = os.path.join(ci, "cmux-tui-point-channel.sh")
        shutil.copy(SCRIPT, script)
        # Its git fetches run through its sibling scripts/ci/timeout.sh (#69444); without it the git fallback never answers.
        shutil.copy(os.path.join(ROOT, "scripts", "ci", "timeout.sh"), os.path.join(ci, "timeout.sh"))
        for path, text in ((os.path.join(bin_dir, "curl"), FAKE_CURL), (os.path.join(ci, "upload-r2-object.py"), FAKE_UPLOAD)):
            with open(path, "w") as handle:
                handle.write(text)
            os.chmod(path, os.stat(path).st_mode | stat.S_IXUSR)
        os.chmod(script, os.stat(script).st_mode | stat.S_IXUSR)
        if current is not None:
            open(os.path.join(state, "object"), "w").write(current)
        if current_signed is not None:
            open(os.path.join(state, "signed"), "w").write(current_signed)
        if race is not None:
            open(os.path.join(state, "race"), "w").write(race)
        full = dict(os.environ, PATH=f"{bin_dir}:{os.environ['PATH']}", STATE=state, GITHUB_SHA=SHA,
                    GITHUB_RUN_ID="5", GITHUB_API_URL="https://api.github.invalid",
                    GITHUB_REPOSITORY="manaflow-ai/cmux", GH_TOKEN="x", R2_ENDPOINT="https://r2.invalid",
                    FAKE_ORDER=",".join(ORDER), CHANNEL=channel, POINT_COMPARE_RETRY_SLEEP="0",
                    POINT_GIT_DIR=tmp)
        full.update(env)
        result = subprocess.run(["bash", script, channel, KEY], env=full, capture_output=True,
                                text=True, timeout=60)
        path = os.path.join(state, "object")
        after = open(path).read() if os.path.exists(path) else None
        signed_path = os.path.join(state, "signed")
        if env.get("SIGNED_OUT") and os.path.exists(signed_path):
            shutil.copy(signed_path, env["SIGNED_OUT"])
        log = os.path.join(state, "upload.log")
        uploads = open(log).read().splitlines() if os.path.exists(log) else []
        return result, after, uploads


def commit_of(text):
    try:
        return json.loads(text).get("commit")
    except (TypeError, ValueError):
        return None


def same_instant(at, want):
    """git 2.45+ prints a UTC committer time as "Z", older git as "+00:00"; both are the same instant."""
    try:
        return datetime.fromisoformat(str(at).replace("Z", "+00:00")) == datetime.fromisoformat(want)
    except ValueError:
        return False


def main():
    # No pointer yet: the first write, which must not replace one another run wrote.
    result, after, uploads = run()
    _check(result.returncode == 0 and commit_of(after) == SHA, f"a first pointer is written: {result.stdout}{result.stderr}")
    _check(uploads == ["write-once cmux-tui/channels/feat-cmux-next.json"], f"the first write is write-once: {uploads}")
    channel = json.loads(after or "{}")
    _check(channel.get("key") == KEY and sorted(channel.get("binaries", {})) == [
        "cmux-tui-acpmux-aarch64-unknown-linux-musl", "cmux-tui-acpmux-x86_64-unknown-linux-musl",
        "cmux-tui-rd-x86_64-unknown-linux-gnu"],
        f"the pointer names the tree, its acpmux and cmux-rd binaries, and no notices: {after}")

    # The commit's committer time rides along as "committed_at", so agent hosts can
    # take the newer of this file and the controller's marker; when git cannot
    # read the commit the field is left out, never guessed.
    _check("committed_at" not in channel, f"no committed_at when git cannot read the commit: {after}")
    with tempfile.TemporaryDirectory() as repo:
        git_env = dict(os.environ, GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@example.invalid",
                       GIT_COMMITTER_NAME="t", GIT_COMMITTER_EMAIL="t@example.invalid",
                       GIT_AUTHOR_DATE="2026-11-28T23:00:00+00:00", GIT_COMMITTER_DATE="2026-11-29T04:10:00+00:00")
        subprocess.run(["git", "init", "-q", repo], check=True, env=git_env)
        subprocess.run(["git", "-C", repo, "commit", "-q", "--allow-empty", "-m", "x"], check=True, env=git_env)
        head = subprocess.run(["git", "-C", repo, "rev-parse", "HEAD"], check=True, env=git_env,
                              capture_output=True, text=True).stdout.strip()
        result, after, _ = run(GITHUB_SHA=head, POINT_GIT_DIR=repo)
        timed = json.loads(after or "{}")
        _check(result.returncode == 0 and timed.get("commit") == head and
               same_instant(timed.get("committed_at"), "2026-11-29T04:10:00+00:00"),
               f"the pointer carries the commit's committer time: {after} {result.stderr}")

    # An older commit: moved, by a swap on the bytes that were compared.
    result, after, uploads = run(pointer(OLD))
    _check(result.returncode == 0 and commit_of(after) == SHA, f"an older pointer moves forward: {result.stdout}{result.stderr}")
    _check(uploads == ["replace cmux-tui/channels/feat-cmux-next.json"], f"the move is a compare-and-swap: {uploads}")

    # Everything but "ahead" leaves the pointer, exit 0.
    cases = [
        ("a newer pointer", pointer(NEWER), {}),
        ("a pointer on a commit the branch does not have (diverged)", pointer("e" * 40), {}),
        ("the same commit (identical)", pointer(SHA, key="f" * 40), {}),
        ("a compare that fails", pointer(OLD), {"FAKE_COMPARE": "fail"}),
        ("a compare that answers no status", pointer(OLD), {"FAKE_COMPARE": "junk"}),
        ("a channel read that fails", pointer(OLD), {"FAKE_READ_CODE": "503"}),
        ("a channel read with no answer", pointer(OLD), {"FAKE_READ_CODE": "000"}),
    ]
    for why, current, env in cases:
        result, after, uploads = run(current, **env)
        _check(result.returncode == 0 and after == current and not uploads,
               f"{why}: left as it is (exit {result.returncode}, uploads {uploads}): {result.stdout}{result.stderr}")

    # A file that names no commit proves nothing about ancestry: an older run
    # must not overwrite it, so it is left for a person to look at.
    for why, current in [
        ("a pointer that is not JSON", "not json"),
        ("a pointer without a commit", '{"key": "' + "a" * 40 + '"}'),
        ("a pointer with a malformed commit", pointer("not-a-commit")),
    ]:
        result, after, uploads = run(current)
        _check(result.returncode == 0 and after == current and not uploads,
               f"{why}: left as it is (exit {result.returncode}, uploads {uploads}): {result.stdout}{result.stderr}")

    # Two runs at once: a newer push writes between this run's compare and its
    # write. The swap fails, the pointer is read again, and this run, now
    # behind, leaves the newer pointer.
    result, after, uploads = run(pointer(OLDER), race=pointer(NEWER))
    _check(result.returncode == 0 and commit_of(after) == NEWER,
           f"an older run that loses the race never moves the pointer back: {after} {result.stdout}{result.stderr}")
    _check(len(uploads) == 1, f"one write attempt, then a read: {uploads}")
    # An older push writes first: this run reads it, is still ahead, and writes.
    result, after, uploads = run(pointer(OLDER), race=pointer(OLD))
    _check(result.returncode == 0 and commit_of(after) == SHA and len(uploads) == 2,
           f"a newer run that loses the race tries again: {uploads} {result.stdout}{result.stderr}")
    # Another run writes the first pointer first: this one compares with it.
    result, after, uploads = run(None, race=pointer(NEWER))
    _check(result.returncode == 0 and commit_of(after) == NEWER,
           f"a first write that loses the race compares again: {after} {result.stdout}{result.stderr}")

    # The compare API never answers: asked three times, then git answers from the
    # branch's history. An ancestor moves the pointer; anything else leaves it.
    with tempfile.TemporaryDirectory() as repo:
        git = lambda *a: subprocess.run(["git", "-C", repo, *a], check=True, capture_output=True, text=True).stdout.strip()
        git("init", "-q")
        git("config", "user.email", "ci@invalid")
        git("config", "user.name", "ci")
        git("commit", "-q", "--allow-empty", "-m", "base")
        base = git("rev-parse", "HEAD")
        git("commit", "-q", "--allow-empty", "-m", "this push")
        head = git("rev-parse", "HEAD")
        git("checkout", "-q", "-b", "side", base)
        git("commit", "-q", "--allow-empty", "-m", "elsewhere")
        side = git("rev-parse", "HEAD")
        git("checkout", "-q", "--detach", head)
        git("remote", "add", "origin", repo)
        for mode in ("fail", "junk"):
            result, after, uploads = run(pointer(base), FAKE_COMPARE=mode, GITHUB_SHA=head, POINT_GIT_DIR=repo)
            _check(result.returncode == 0 and commit_of(after) == head and uploads == ["replace cmux-tui/channels/feat-cmux-next.json"],
                   f"a compare that answers {mode} falls back to git, which finds the ancestor: {uploads} {result.stdout}{result.stderr}")
        result, after, uploads = run(pointer(side), FAKE_COMPARE="fail", GITHUB_SHA=head, POINT_GIT_DIR=repo)
        _check(result.returncode == 0 and commit_of(after) == side and not uploads,
               f"git does not find a diverged commit among the ancestors: left as it is: {uploads} {result.stdout}{result.stderr}")
        result, after, uploads = run(pointer(head), FAKE_COMPARE="fail", GITHUB_SHA=base, POINT_GIT_DIR=repo)
        _check(result.returncode == 0 and commit_of(after) == head and not uploads,
               f"git does not move the pointer back to an ancestor: {uploads} {result.stdout}{result.stderr}")

    # A tree that is not daemon-tested is not pointed at.
    result, after, uploads = run(pointer(OLD), FAKE_MARKER="0")
    _check(result.returncode == 0 and commit_of(after) == OLD and not uploads, "an untested tree is not pointed at")
    # A daemon-tested tree that is not published yet (the marker is written on a pass, published or not):
    # the channel stays and the job stays green; a read that fails is still an error.
    result, after, uploads = run(pointer(OLD), FAKE_PUBLISHED="0")
    _check(result.returncode == 0 and commit_of(after) == OLD and not uploads and "not published yet" in result.stdout,
           f"a tested, unpublished tree is not pointed at and the job stays green: {uploads} {result.stdout}{result.stderr}")
    result, after, uploads = run(pointer(OLD), FAKE_PUBLISHED="fail")
    _check(result.returncode != 0 and commit_of(after) == OLD and not uploads,
           f"a failed completion.json read is an error, not a pass: {uploads} {result.stdout}{result.stderr}")

    # The Windows channel: the tree's Windows acpmux, from completion-windows.json.
    result, after, uploads = run(channel="windows-feat-cmux-next")
    channel = json.loads(after or "{}")
    _check(result.returncode == 0 and channel.get("commit") == SHA and channel.get("key") == KEY
           and channel.get("binaries") == {"cmux-tui-acpmux-x86_64-pc-windows-gnu.exe": "4" * 64},
           f"the Windows channel names only the tree's Windows acpmux: {after} {result.stdout}{result.stderr}")
    _check(uploads == ["write-once cmux-tui/channels/windows-feat-cmux-next.json"], f"its own object: {uploads}")
    # A tree with no Windows build leaves the Windows channel where it is.
    result, after, uploads = run(pointer(OLD), channel="windows-feat-cmux-next", FAKE_WINDOWS="0")
    _check(result.returncode == 0 and commit_of(after) == OLD and not uploads,
           f"a tree without Windows is not pointed at: {uploads} {result.stdout}{result.stderr}")
    # The Windows acpmux is an optional companion: a tree whose Windows build has only the daemon
    # leaves the channel where it is, and the job stays green.
    result, after, uploads = run(pointer(OLD), channel="windows-feat-cmux-next", FAKE_WINDOWS="daemon")
    _check(result.returncode == 0 and commit_of(after) == OLD and not uploads,
           f"a Windows tree without acpmux is not pointed at: {uploads} {result.stdout}{result.stderr}")

    # With SIGNING_KEY set, a signed hybrid envelope (.signed.json) is published beside the legacy
    # channel file, carrying purpose cmux-acpmux-channel, bounded expires_at, and cmux-tui digests.
    with tempfile.TemporaryDirectory() as sig_tmp:
        ed_pem = os.path.join(sig_tmp, "ed.pem")
        if subprocess.run(["openssl", "genpkey", "-algorithm", "ed25519", "-out", ed_pem],
                          capture_output=True).returncode == 0:
            der = subprocess.run(["openssl", "pkey", "-in", ed_pem, "-pubout", "-outform", "DER"],
                                 capture_output=True, check=True).stdout
            raw = der[-32:]
            import base64
            key_id = hashlib.sha256(raw).hexdigest()[:16]
            keys_path = os.path.join(sig_tmp, "keys.json")
            with open(keys_path, "w") as handle:
                json.dump({"keys": [{"id": key_id, "ed25519": base64.b64encode(raw).decode()}]}, handle)
            signed_out = os.path.join(sig_tmp, "channel.signed.json")
            result, after, uploads = run(
                SIGNING_KEY=open(ed_pem).read(),
                CMUX_POINT_REPO_ROOT=ROOT,
                CMUX_CHANNEL_KEYS=keys_path,
                SIGNED_OUT=signed_out,
            )
            _check(result.returncode == 0, f"signed channel publish succeeded: {result.stdout}{result.stderr}")
            _check("write-once cmux-tui/channels/feat-cmux-next.signed.json" in uploads,
                   f"signed channel uploaded via CAS beside legacy channel: {uploads}")
            _check(os.path.exists(signed_out), "signed channel file written")
            if os.path.exists(signed_out):
                verify = subprocess.run(
                    [sys.executable, os.path.join(ROOT, "scripts", "cmux-next", "web-ota-pointer.py"),
                     "verify", "--pointer", signed_out, "--keys", keys_path,
                     "--channel", "feat-cmux-next", "--purpose", "cmux-acpmux-channel"],
                    capture_output=True, text=True,
                )
                _check(verify.returncode == 0, f"signed channel verifies: {verify.stdout}{verify.stderr}")
                if verify.returncode == 0:
                    payload = json.loads(verify.stdout)
                    _check(payload.get("expires_at", 0) > payload.get("published_at", 0),
                           f"signed channel carries bounded expires_at: {payload}")
                    _check("cmux-tui-x86_64-unknown-linux-musl" in payload.get("binaries", {}),
                           f"signed channel covers cmux-tui binary digest: {payload}")
            # A classical-only ahead run must not overwrite an existing hybrid-signed .signed.json.
            hybrid_old_payload = base64.b64encode(json.dumps({"commit": OLD}).encode()).decode()
            hybrid_old = json.dumps({
                "schema": 1,
                "payload": hybrid_old_payload,
                "signatures": [
                    {"key_id": key_id, "sig": "AAAA"},
                    {"key_id": "1111111111111111", "alg": "ml-dsa-87", "sig": "BBBB"},
                ],
            })
            result, after, uploads = run(
                pointer(OLD),
                current_signed=hybrid_old,
                SIGNING_KEY=open(ed_pem).read(),
                CMUX_POINT_REPO_ROOT=ROOT,
                CMUX_CHANNEL_KEYS=keys_path,
            )
            _check(result.returncode == 0, f"hybrid downgrade guard exited 0: {result.stdout}{result.stderr}")
            _check("replace cmux-tui/channels/feat-cmux-next.signed.json" not in uploads
                   and "write-once cmux-tui/channels/feat-cmux-next.signed.json" not in uploads,
                   f"classical-only ahead run must not overwrite hybrid .signed.json: {uploads}")

    if FAILURES:
        for failure in FAILURES:
            print(f"FAIL: {failure}")
        return 1
    print("PASS: the feat-cmux-next channel moves only forward and fails closed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
