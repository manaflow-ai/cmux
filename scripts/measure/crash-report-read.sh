#!/bin/bash
# Read the cmux crash reports a fleet Mac holds, in a form a Linux lane can symbolicate.
#
# A walk that loses its app names only the report's file and its top symbols. Those are often the nearest
# exported symbol of a stripped image (Chromium Embedded Framework frames read "ChromeWebAppShortcutCopierMain"),
# which says nothing. This prints, per cmux*.ips modified since `since=`, the exception, termination and asi
# lines, every image's name, UUID and load address, and each frame of the crashed thread and of
# lastExceptionBacktrace as image + offset, so the CEF `-debug` asset or the app's dSYM can name it. It also
# prints the FATAL / Check failed lines of every recent cef.log and cef.previous.log under
# ~/Library/Application Support (Chromium writes a CHECK's message there, not to stdout).
#
# Named CEF frames: given the pin's `-debug` asset as the run's CEF archive (`--cef sha256:<cef-manifest.json
# debug_sha256>`, unpacked as $CMUX_CI_CEF_DIR), each Chromium Embedded Framework frame also prints its function
# and file:line from the unstripped binary (atos), when the report's CEF image UUID is that binary's. A report of
# another pin prints "uuid differs" and stays as offsets (cmux#66083: its frames read ChromeWebAppShortcutCopierMain).
#
# Read only: it launches, kills and deletes nothing. Paths under the home folder print as ~.
#   cmux-ci run --class light --label measure --target-worker HOST \
#     --script scripts/measure/crash-report-read.sh --ref <sha> --arg=since=2026-11-28T20:00:00Z [--arg=name=cmux-2026-11-28-123712] \
#     [--cef sha256:<debug_sha256>] [--arg=offset=105546716 ... --arg=uuid=<the report's CEF image uuid>]
#
# offset= (repeatable, decimal or 0x hex) names CEF image offsets copied from a report held on another Mac, so
# any fleet Mac can name them: with uuid= (the report's CEF image UUID) it refuses names from a different binary.
# Python 3.9 (a Mac's /usr/bin/python3) runs the body below.
exec "${CRR_PYTHON:-/usr/bin/python3}" -I - "$@" <<'PY'
import datetime as dt
import json
import os
import subprocess
import sys
from pathlib import Path

HOME = str(Path.home())
CEF = "Chromium Embedded Framework"


def unstripped_cef():
    """(path, UUID, __TEXT vmaddr) of the unstripped CEF binary under $CMUX_CI_CEF_DIR, or None."""
    root = os.environ.get("CMUX_CI_CEF_DIR", "")
    if not root or not os.path.isdir(root):
        return None
    found = None
    for folder, _dirs, files in os.walk(root):
        if CEF + ".unstripped" in files:
            found = os.path.join(folder, CEF + ".unstripped")
            break
    if found is None:
        print(f"CRR cef symbols: no {CEF}.unstripped under $CMUX_CI_CEF_DIR (pass the -debug asset)")
        return None
    try:
        uuid = subprocess.run(["dwarfdump", "--uuid", "--arch", "arm64", found], capture_output=True, text=True,
                              timeout=60).stdout.split()[1].upper()
        load = subprocess.run(["otool", "-arch", "arm64", "-l", found], capture_output=True, text=True, timeout=120).stdout
    except (OSError, IndexError, subprocess.SubprocessError) as error:
        print(f"CRR cef symbols: cannot read {found}: {error}")
        return None
    text_vm, in_text = None, False
    for line in load.splitlines():
        words = line.split()
        if words[:2] == ["segname", "__TEXT"]:
            in_text = True
        elif in_text and words[:1] == ["vmaddr"]:
            text_vm = int(words[1], 16)
            break
    if text_vm is None:
        print(f"CRR cef symbols: no __TEXT segment in {found}")
        return None
    print(f"CRR cef symbols uuid={uuid} vmaddr=0x{text_vm:x}")
    return found, uuid, text_vm


SYMBOLS = None


def cef_names(offsets):
    """atos names for CEF image offsets, one per offset ("" when there is no unstripped binary)."""
    if SYMBOLS is None or not offsets:
        return [""] * len(offsets)
    path, _uuid, text_vm = SYMBOLS
    try:
        out = subprocess.run(["atos", "-arch", "arm64", "-o", path, "-l", hex(text_vm)]
                             + [hex(text_vm + o) for o in offsets], capture_output=True, text=True, timeout=300).stdout
    except (OSError, subprocess.SubprocessError) as error:
        return [f"(atos: {error})"] * len(offsets)
    names = out.splitlines()
    return names + [""] * (len(offsets) - len(names))


def tidy(text):
    return str(text).replace(HOME, "~")


OFFSETS, WANT_UUID = [], ""


def args():
    global WANT_UUID
    since, name = None, ""
    for arg in sys.argv[1:]:
        if arg.startswith("offset="):
            OFFSETS.append(int(arg[7:], 0))
        elif arg.startswith("uuid="):
            WANT_UUID = arg[5:].upper()
        elif arg.startswith("since="):
            since = dt.datetime.fromisoformat(arg[6:].replace("Z", "+00:00")).timestamp()
        elif arg.startswith("name="):
            name = arg[5:]
        else:
            sys.exit(f"unknown argument: {arg}")
    return since if since is not None else (dt.datetime.now().timestamp() - 86400), name


def frames(thread, images, limit=60):
    out, picked = [], (thread or {}).get("frames", [])[:limit]
    matched = SYMBOLS is not None
    named = {}
    cef_offsets = [f.get("imageOffset", 0) for f in picked
                   if 0 <= f.get("imageIndex", -1) < len(images) and images[f["imageIndex"]].get("name") == CEF
                   and matched and (images[f["imageIndex"]].get("uuid") or "").upper() == SYMBOLS[1]]
    for offset, name in zip(cef_offsets, cef_names(cef_offsets)):
        named[offset] = name
    for frame in picked:
        image = images[frame.get("imageIndex", -1)] if 0 <= frame.get("imageIndex", -1) < len(images) else {}
        line = (f"    {image.get('name', '?')} +0x{frame.get('imageOffset', 0):x}"
                f" {frame.get('symbol', '')}{'+' + str(frame['symbolLocation']) if 'symbolLocation' in frame else ''}")
        if image.get("name") == CEF and frame.get("imageOffset", 0) in named:
            line += f"  => {named[frame.get('imageOffset', 0)]}"
        out.append(line)
    return out


def report(path):
    text = path.read_text(errors="replace")
    head, _, body = text.partition("\n")
    try:
        header, data = json.loads(head), json.loads(body)
    except json.JSONDecodeError as error:
        print(f"CRR {tidy(path)}: not parsed ({error})")
        return
    images = data.get("usedImages", [])
    print(f"CRR report {path.name} app={header.get('app_name')} version={header.get('app_version')}"
          f" build={header.get('build_version')} time={header.get('timestamp')}")
    print(f"CRR exception {json.dumps(data.get('exception'))}")
    print(f"CRR termination {tidy(json.dumps(data.get('termination')))}")
    for key in ("asi", "crashInfo", "ktriageinfo"):
        if data.get(key):
            print(f"CRR {key} {tidy(json.dumps(data[key]))[:2000]}")
    if SYMBOLS is not None:
        for image in images:
            if image.get("name") == CEF and (image.get("uuid") or "").upper() != SYMBOLS[1]:
                print(f"CRR cef symbols: uuid differs (report {image.get('uuid')}): CEF frames stay offsets")
    threads = data.get("threads", [])
    crashed = next((t for t in threads if t.get("triggered")), None)
    if crashed is None and isinstance(data.get("faultingThread"), int) and data["faultingThread"] < len(threads):
        crashed = threads[data["faultingThread"]]
    print(f"CRR crashed thread name={crashed.get('name') if crashed else None}"
          f" queue={crashed.get('queue') if crashed else None} index={threads.index(crashed) if crashed else None}")
    for line in frames(crashed, images):
        print(line)
    if data.get("lastExceptionBacktrace"):
        print("CRR lastExceptionBacktrace")
        for line in frames({"frames": data["lastExceptionBacktrace"]}, images):
            print(line)
    main = threads[0] if threads else None
    if main is not None and main is not crashed:
        print("CRR main thread")
        for line in frames(main, images, 30):
            print(line)
    for image in images:
        if image.get("name"):
            print(f"CRR image {image.get('name')} uuid={image.get('uuid')} base=0x{image.get('base', 0):x}"
                  f" size={image.get('size')} arch={image.get('arch')}")


def cef_logs(since):
    support = Path(HOME, "Library/Application Support")
    if not support.is_dir():
        return
    for root, dirs, files in os.walk(support):
        depth = Path(root).relative_to(support).parts
        if len(depth) > 4:
            dirs[:] = []
            continue
        for name in files:
            if name not in ("cef.log", "cef.previous.log"):
                continue
            path = Path(root, name)
            try:
                if path.stat().st_mtime < since:
                    continue
                lines = path.read_text(errors="replace").splitlines()
            except OSError:
                continue
            hits = [line for line in lines if "FATAL" in line or "Check failed" in line or "NOTREACHED" in line]
            print(f"CRR cef log {tidy(path)} lines={len(lines)} fatal={len(hits)}")
            for line in hits[-20:]:
                print(f"    {tidy(line)[:600]}")


def name_offsets():
    """Name offset= arguments: CEF offsets from a report that lives on another Mac."""
    if SYMBOLS is None:
        print("CRR cef offsets: no unstripped binary (pass --cef sha256:<debug_sha256>): not named")
        return
    if WANT_UUID and WANT_UUID != SYMBOLS[1]:
        print(f"CRR cef offsets: uuid differs (report {WANT_UUID}, binary {SYMBOLS[1]}): not named")
        return
    for offset, name in zip(OFFSETS, cef_names(OFFSETS)):
        print(f"CRR cef offset +0x{offset:x} ({offset}) => {name}")


def main():
    global SYMBOLS
    since, name = args()
    SYMBOLS = unstripped_cef()
    if OFFSETS:
        name_offsets()
    found = 0
    for folder in (Path(HOME, "Library/Logs/DiagnosticReports"), Path("/Library/Logs/DiagnosticReports")):
        if not folder.is_dir():
            print(f"CRR folder {tidy(folder)} missing")
            continue
        for path in sorted(folder.glob("*.ips"), key=lambda p: p.stat().st_mtime):
            lowered = path.name.lower()
            if not lowered.startswith("cmux") or name not in path.name or path.stat().st_mtime < since:
                continue
            found += 1
            report(path)
    print(f"CRR reports {found}")
    cef_logs(since)


if __name__ == "__main__":
    main()
PY
