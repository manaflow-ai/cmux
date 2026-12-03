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
#
# disasm=N (with offset=) reads what an offset's function does when atos only gives the nearest export (the
# pinned release has no local symbols or DWARF, cmux#66083). For each offset it finds the enclosing function
# from LC_FUNCTION_STARTS and prints one `CRR fn` line: its start, size, brk immediates (a trap), the C strings
# it loads (adrp+add into a section of the file), and its call targets with atos's nearest export. That tells a
# PartitionAlloc out-of-memory path from a CHECK without a dSYM. The N innermost offsets also print their
# disassembly (up to 4 KB before the offset, 64 bytes after) as `CRR disasm` lines.
# Python 3.9 (a Mac's /usr/bin/python3) runs the body below.
exec "${CRR_PYTHON:-/usr/bin/python3}" -I - "$@" <<'PY'
import bisect
import datetime as dt
import json
import os
import re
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


OFFSETS, WANT_UUID, DISASM = [], "", -1


def args():
    global WANT_UUID, DISASM
    since, name = None, ""
    for arg in sys.argv[1:]:
        if arg.startswith("offset="):
            OFFSETS.append(int(arg[7:], 0))
        elif arg.startswith("disasm="):
            DISASM = int(arg[7:])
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


def sections(path):
    """[(vmaddr, size, fileoff, name)] of every section in the arm64 slice, from otool -l."""
    out = subprocess.run(["otool", "-arch", "arm64", "-l", path], capture_output=True, text=True, timeout=120).stdout
    found, current = [], None
    for line in out.splitlines():
        words = line.split()
        if words[:1] == ["sectname"]:
            current = {"name": words[1]}
        elif current is not None and len(words) == 2 and words[0] in ("segname", "addr", "size", "offset"):
            current[words[0]] = words[1]
            if all(k in current for k in ("segname", "addr", "size", "offset")):
                found.append((int(current["addr"], 16), int(current["size"], 16), int(current["offset"]),
                              current["segname"] + "," + current["name"]))
                current = None
    return found


def thin_arm64(path):
    """A path to the arm64 slice alone (llvm-objdump's generic mode reads one slice)."""
    archs = subprocess.run(["lipo", "-archs", path], capture_output=True, text=True, timeout=60).stdout.split()
    if len(archs) <= 1:
        return path
    thin = os.path.join(os.environ.get("TMPDIR", "/tmp"), "crr-cef-arm64")
    subprocess.run(["lipo", "-thin", "arm64", "-output", thin, path], check=True, timeout=300)
    return thin


def cstring(handle, table, address):
    for start, size, fileoff, _name in table:
        if start <= address < start + size and fileoff:
            handle.seek(fileoff + address - start)
            raw = handle.read(240).split(b"\0", 1)[0]
            text = raw.decode("utf-8", "replace")
            if raw and all(32 <= b < 127 or b in (9, 10) for b in raw):
                return text
            return None
    return None


INSN = re.compile(r"^\s*([0-9a-f]+):\s+(\S+)\s*(.*)$")


def disassemble(path, start, stop):
    out = subprocess.run(["objdump", "-d", "--no-show-raw-insn", "--print-imm-hex",
                          f"--start-address=0x{start:x}", f"--stop-address=0x{stop:x}", path],
                         capture_output=True, text=True, timeout=300)
    rows = []
    for line in out.stdout.splitlines():
        match = INSN.match(line)
        if match:
            rows.append((int(match.group(1), 16), match.group(2), match.group(3).split("//")[0].strip()))
    if not rows and out.stderr:
        print(f"CRR disasm objdump: {out.stderr.strip()[:300]}")
    return rows


def disasm_offsets():
    """CRR fn (and CRR disasm) lines for every offset= argument: what its enclosing function does."""
    if SYMBOLS is None or DISASM < 0 or not OFFSETS:
        return
    if WANT_UUID and WANT_UUID != SYMBOLS[1]:
        return
    path, _uuid, text_vm = SYMBOLS
    try:
        thin = thin_arm64(path)
        starts_out = ""
        for flag in ("--function-starts", "--function-starts=addrs"):
            starts_out = subprocess.run(["objdump", "--macho", flag, thin], capture_output=True, text=True,
                                        timeout=300).stdout
            if starts_out.count("\n") > 2:
                break
        table = sections(path)
    except (OSError, subprocess.SubprocessError) as error:
        print(f"CRR disasm: cannot read {path}: {error}")
        return
    starts = sorted({int(w, 16) for w in re.findall(r"\b(?:0x)?([0-9a-f]{6,16})\b", starts_out)})
    print(f"CRR disasm function starts={len(starts)} sections={len(table)}")
    with open(thin, "rb") as handle:
        for index, offset in enumerate(OFFSETS):
            address = text_vm + offset
            at = bisect.bisect_right(starts, address) - 1
            begin = starts[at] if at >= 0 and address - starts[at] < 0x40000 else max(text_vm, address - 0x400)
            end = starts[at + 1] if 0 <= at < len(starts) - 1 else address + 0x40
            end = min(end, address + 0x4000)
            rows = disassemble(thin, begin, end)
            pages, strings, calls, traps = {}, [], [], []
            for where, op, operands in rows:
                regs = [r.strip() for r in operands.split(",")]
                if op == "adrp" and len(regs) >= 2:
                    target = re.search(r"0x([0-9a-f]+)", regs[1])
                    if target:
                        pages[regs[0]] = int(target.group(1), 16)
                elif op == "add" and len(regs) >= 3 and regs[1] in pages and regs[2].startswith("#"):
                    text = cstring(handle, table, pages[regs[1]] + int(regs[2][1:], 0))
                    if text is not None and text not in strings:
                        strings.append(text)
                elif op in ("bl", "b") and operands:
                    target = re.match(r"0x([0-9a-f]+)", operands)
                    if target:
                        calls.append(int(target.group(1), 16))
                elif op == "brk":
                    traps.append(f"{operands}@+0x{where - text_vm:x}")
            names = cef_names([c - text_vm for c in dict.fromkeys(calls)][:40])
            called = [f"+0x{c - text_vm:x}={n.split(' (in ')[0]}" for c, n in zip(dict.fromkeys(calls), names)]
            print(f"CRR fn offset=+0x{offset:x} start=+0x{begin - text_vm:x} size=0x{end - begin:x}"
                  f" at=+0x{address - begin:x} insns={len(rows)} brk={traps}")
            print(f"CRR fn strings {json.dumps(strings[:40])}")
            print(f"CRR fn calls {called[:40]}")
            if index < DISASM:
                for where, op, operands in rows:
                    if address - 0x1000 <= where <= address + 0x40:
                        mark = "  <= frame" if where == address else ""
                        print(f"CRR disasm +0x{where - text_vm:x} {op} {operands}{mark}")


def main():
    global SYMBOLS
    since, name = args()
    SYMBOLS = unstripped_cef()
    if OFFSETS:
        name_offsets()
        disasm_offsets()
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
