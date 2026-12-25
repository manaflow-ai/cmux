#!/usr/bin/env python3
"""Per-Mach-O signing manifest of a signed .app, and a compare of two of them.

  signed-app-manifest.py manifest APP [--encode]
      Prints one JSON object: the app's main executable and, for every Mach-O file in the bundle (keyed by its path
      inside the bundle), the signature's identifier, Team ID, entitlements and designated requirement. --encode prints
      it as one log line instead: "signed-app-manifest: " + base64(zlib(JSON)).
  signed-app-manifest.py compare LIVE SHADOW [--summary FILE]
      LIVE and SHADOW are each an .app, a manifest JSON file, or a log holding an encoded manifest line (the last one
      wins). Prints a markdown report (and appends it to FILE). Exit 0: match. Exit 1: mismatch. Exit 2: bad input.

Used by the nightly's signer shadow (docs/ci/nightly-workflow-notes/2026-12-11-signer-shadow-parity.md): the shadow
signs the same unsigned app through the signer with scripts/sign-cmux-bundle.sh, and this compares it with the app
that night's live step signed. CDHashes and timestamps differ between two signings by design, so they are not
compared. A Mach-O that only one side has (live moves the Chromium runtime and the packs out of the bundle when they
are on) is counted, not compared. "match" needs the main executable on both sides, at least one shared Mach-O and no
difference in the four fields on any shared one.
"""
from __future__ import annotations

import argparse
import base64
import json
import os
import plistlib
import re
import subprocess
import sys
import zlib
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

MARKER = "signed-app-manifest: "
FIELDS = ("identifier", "team", "entitlements", "requirement")
MACHO_MAGICS = {
    b"\xfe\xed\xfa\xce", b"\xce\xfa\xed\xfe",  # 32-bit
    b"\xfe\xed\xfa\xcf", b"\xcf\xfa\xed\xfe",  # 64-bit
}
FAT_MAGICS = {b"\xca\xfe\xba\xbe", b"\xca\xfe\xba\xbf"}
MAX_ROWS = 40


def is_macho(path: Path) -> bool:
    try:
        with path.open("rb") as f:
            head = f.read(8)
    except OSError:
        return False
    if len(head) < 8:
        return False
    if head[:4] in MACHO_MAGICS:
        return True
    # A Java class file shares the fat magic; its next word is a version (>= 45), a fat file's is a small arch count.
    return head[:4] in FAT_MAGICS and 0 < int.from_bytes(head[4:8], "big") < 20


def macho_files(app: Path) -> list[str]:
    found = []
    if not app.is_dir():
        return found
    stack = [(os.fspath(app), "")]
    while stack:
        cur, rel_prefix = stack.pop()
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            stack.append((entry.path, f"{rel_prefix}{entry.name}/"))
                        elif not entry.is_symlink() and is_macho(Path(entry.path)):
                            found.append(f"{rel_prefix}{entry.name}")
                    except OSError:
                        pass
        except OSError:
            pass
    found.sort()
    return found


def _codesign(*args: str) -> subprocess.CompletedProcess:
    return subprocess.run(["/usr/bin/codesign", *args], capture_output=True, text=False, check=False)


def _plain(value):
    """plistlib values as JSON values (data as base64), so a manifest round-trips through JSON."""
    if isinstance(value, dict):
        return {k: _plain(v) for k, v in sorted(value.items())}
    if isinstance(value, list):
        return [_plain(v) for v in value]
    if isinstance(value, bytes):
        return {"data": base64.b64encode(value).decode()}
    if hasattr(value, "isoformat"):
        return value.isoformat()
    return value


def parse_details(text: str) -> dict:
    out = {}
    for key, field in (("Identifier", "identifier"), ("TeamIdentifier", "team")):
        m = re.search(rf"^{key}=(.*)$", text, re.M)
        out[field] = m.group(1).strip() if m else None
    if out["team"] == "not set":
        out["team"] = None
    return out


def parse_entitlements(raw: bytes) -> dict:
    start = raw.find(b"<?xml")
    if start < 0:
        start = raw.find(b"<plist")
    if start < 0:
        return {}
    return _plain(plistlib.loads(raw[start:]))


def parse_requirement(text: str) -> str | None:
    for line in text.splitlines():
        line = line.strip().lstrip("#").strip()
        if line.startswith("designated =>"):
            return line[len("designated =>"):].strip()
    return None


def describe(path: Path) -> dict:
    details = _codesign("-d", "--verbose=4", str(path))
    text = (details.stdout + details.stderr).decode("utf-8", "replace")
    if details.returncode != 0:
        return {"signed": False, "error": text.strip().splitlines()[-1:] or [""]}
    entry = {"signed": True, **parse_details(text)}
    ents = _codesign("-d", "--entitlements", "-", "--xml", str(path))
    if ents.returncode != 0:
        ents = _codesign("-d", "--entitlements", ":-", str(path))
    entry["entitlements"] = parse_entitlements(ents.stdout)
    req = _codesign("-d", "-r-", str(path))
    entry["requirement"] = parse_requirement((req.stdout + req.stderr).decode("utf-8", "replace"))
    return entry


def info_plist(app: Path) -> dict:
    try:
        return plistlib.loads((app / "Contents" / "Info.plist").read_bytes())
    except (OSError, plistlib.InvalidFileException, ValueError):
        return {}


def main_executable(app: Path) -> str | None:
    name = info_plist(app).get("CFBundleExecutable")
    return f"Contents/MacOS/{name}" if name else None


def manifest(app: Path) -> dict:
    files = macho_files(app)
    with ThreadPoolExecutor(max_workers=8) as pool:
        entries = list(pool.map(lambda rel: describe(app / rel), files))
    return {"app": app.name, "main": main_executable(app), "bundle_id": info_plist(app).get("CFBundleIdentifier"),
            "machos": dict(zip(files, entries))}


def encode(m: dict) -> str:
    raw = json.dumps(m, sort_keys=True, separators=(",", ":")).encode()
    return MARKER + base64.b64encode(zlib.compress(raw, 9)).decode()


def decode_log(text: str) -> dict | None:
    found = None
    for line in text.splitlines():
        at = line.find(MARKER)
        if at >= 0:
            found = line[at + len(MARKER):].strip()
    if found is None:
        return None
    return json.loads(zlib.decompress(base64.b64decode(found)))


def load(source: str) -> dict:
    p = Path(source)
    if p.is_dir():
        return manifest(p)
    text = p.read_text(encoding="utf-8", errors="replace")
    if text.lstrip().startswith("{"):
        return json.loads(text)
    m = decode_log(text)
    if m is None:
        raise ValueError(f"{source}: no {MARKER.strip()} line")
    return m


def renamed(entry: dict, old: str, new: str) -> dict:
    """entry with the bundle id old read as new where it is the whole identifier (in the designated requirement too).
    A helper's own identifier (old + ".helper") is not renamed: the identity step does not change it."""
    out = dict(entry)
    if out.get("identifier") == old:
        out["identifier"] = new
    if out.get("requirement"):
        out["requirement"] = out["requirement"].replace(f'identifier "{old}"', f'identifier "{new}"')
    return out


def compare(live: dict, shadow: dict) -> tuple[bool, str]:
    lm, sm = live.get("machos", {}), shadow.get("machos", {})
    # The shadow signs the build's app as packaged before the channel identity step (nightly.yml
    # inject-nightly-identities.sh sets CFBundleIdentifier after the shadow's input is recorded), so its bundle id is
    # read as live's. Nothing else is normalized.
    old, new = shadow.get("bundle_id"), live.get("bundle_id")
    rename = bool(old and new and old != new)
    if rename:
        sm = {rel: renamed(e, old, new) for rel, e in sm.items()}
    shared = sorted(set(lm) & set(sm))
    live_only = sorted(set(lm) - set(sm))
    shadow_only = sorted(set(sm) - set(lm))
    rows = []
    for rel in shared:
        a, b = lm[rel], sm[rel]
        if not (a.get("signed") and b.get("signed")):
            rows.append((rel, "signed", str(a.get("signed")), str(b.get("signed"))))
            continue
        for field in FIELDS:
            if a.get(field) != b.get(field):
                rows.append((rel, field, json.dumps(a.get(field), sort_keys=True), json.dumps(b.get(field), sort_keys=True)))
    main = live.get("main")
    main_ok = bool(main) and main == shadow.get("main") and main in shared
    ok = main_ok and bool(shared) and not rows
    lines = [
        f"### Signer shadow parity: {'match' if ok else 'MISMATCH'}",
        "",
        f"- Mach-O files compared: {len(shared)} (live only: {len(live_only)}, shadow only: {len(shadow_only)})",
        f"- Main executable `{main}`: {'compared' if main_ok else 'missing on one side'}",
        f"- Differences in identifier, Team ID, entitlements or designated requirement: {len(rows)}",
    ]
    if rename:
        lines.append(f"- The shadow's bundle id `{old}` (before the channel identity step) is read as `{new}`")
    if rows:
        lines += ["", "| Mach-O | Field | Live | Shadow |", "| --- | --- | --- | --- |"]
        for rel, field, a, b in rows[:MAX_ROWS]:
            lines.append(f"| `{rel}` | {field} | `{a[:200]}` | `{b[:200]}` |")
        if len(rows) > MAX_ROWS:
            lines.append(f"| ... {len(rows) - MAX_ROWS} more | | | |")
    for label, items in (("Live only", live_only), ("Shadow only", shadow_only)):
        if items:
            shown = ", ".join(f"`{i}`" for i in items[:10])
            more = f" and {len(items) - 10} more" if len(items) > 10 else ""
            lines += ["", f"{label}: {shown}{more}"]
    return ok, "\n".join(lines) + "\n"


def run(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    m = sub.add_parser("manifest")
    m.add_argument("app", type=Path)
    m.add_argument("--encode", action="store_true")
    c = sub.add_parser("compare")
    c.add_argument("live")
    c.add_argument("shadow")
    c.add_argument("--summary", type=Path)
    args = ap.parse_args(argv)
    if args.cmd == "manifest":
        if not args.app.is_dir():
            print(f"error: {args.app} is not an app bundle", file=sys.stderr)
            return 2
        result = manifest(args.app)
        print(encode(result) if args.encode else json.dumps(result, sort_keys=True, indent=1))
        return 0
    try:
        live, shadow = load(args.live), load(args.shadow)
    except (OSError, ValueError, zlib.error) as e:
        print(f"error: {e}", file=sys.stderr)
        return 2
    ok, report = compare(live, shadow)
    sys.stdout.write(report)
    if args.summary:
        with args.summary.open("a", encoding="utf-8") as f:
            f.write(report)
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(run(sys.argv[1:]))
