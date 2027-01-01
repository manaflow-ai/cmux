#!/usr/bin/env python3
"""Behavior tests of scripts/cmux-next/bundle-size.py on small synthetic apps."""

from __future__ import annotations

import json
import os
import plistlib
import struct
import subprocess
import sys
import tempfile
import lzma
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
TOOL = ROOT / "scripts/cmux-next/bundle-size.py"
REAL_BUDGET = ROOT / "scripts/cmux-next/bundle-size-budget.json"
CEF = "Contents/Frameworks/Chromium Embedded Framework.framework"


def write(app: Path, rel: str, size: int) -> None:
    p = app / rel
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_bytes(b"x" * size)


def run(*args: str) -> subprocess.CompletedProcess:
    return subprocess.run([sys.executable, "-I", str(TOOL), *args], capture_output=True, text=True)


def make_app(tmp: Path) -> Path:
    app = tmp / "cmux NEXT.app"
    write(app, "Contents/MacOS/cmux", 1000)
    write(app, f"{CEF}/Versions/A/Chromium Embedded Framework", 3000)
    write(app, f"{CEF}/Versions/A/Resources/v8_context_snapshot.arm64.bin", 100)
    # The framework's top-level links must not count twice.
    os.symlink("A", app / CEF / "Versions/Current")
    os.symlink("Versions/Current/Chromium Embedded Framework", app / CEF / "Chromium Embedded Framework")
    write(app, "Contents/Resources/bin/cmux", 500)
    return app


def budget(tmp: Path, **rules) -> Path:
    p = tmp / "budget.json"
    p.write_text(json.dumps({"schema": 1, "variants": {"arm64": rules}}))
    return p


def test_report_counts_files_once_per_component(tmp: Path) -> None:
    app = make_app(tmp)
    out = tmp / "r.json"
    r = run("report", str(app), "--json", str(out))
    assert r.returncode == 0, r.stderr
    data = json.loads(out.read_text())
    sizes = {c["component"]: c["bytes"] for c in data["components"]}
    assert sizes[CEF] == 3100, sizes
    assert sizes["Contents/MacOS/cmux"] == 1000
    assert sizes["Contents/Resources/bin"] == 500
    assert data["app_bytes"] == 4600


def test_fits_budget(tmp: Path) -> None:
    app = make_app(tmp)
    b = budget(tmp, app_max_bytes=5000, components={CEF: 3100}, forbidden=["**/*.map"])
    r = run("check", str(app), "--budget", str(b), "--variant", "arm64")
    assert r.returncode == 0, r.stderr
    assert "fits" in r.stdout


def test_forbidden_file_fails_and_is_named(tmp: Path) -> None:
    app = make_app(tmp)
    snap = f"{CEF}/Versions/A/Resources/v8_context_snapshot.x86_64.bin"
    write(app, snap, 100)
    write(app, "Contents/Resources/markdown-viewer/app.js.map", 10)
    b = budget(tmp, forbidden=[snap, "**/*.map"])
    r = run("check", str(app), "--budget", str(b), "--variant", "arm64")
    assert r.returncode == 1
    assert f"forbidden: {snap}" in r.stderr, r.stderr
    assert "forbidden: Contents/Resources/markdown-viewer/app.js.map" in r.stderr, r.stderr


def test_component_app_and_dmg_caps(tmp: Path) -> None:
    app = make_app(tmp)
    dmg = tmp / "x.dmg"
    dmg.write_bytes(b"d" * 50)
    b = budget(tmp, app_max_bytes=4599, dmg_max_bytes=49, components={"Contents/MacOS/cmux": 999})
    r = run("check", str(app), "--budget", str(b), "--variant", "arm64", "--dmg", str(dmg))
    assert r.returncode == 1
    assert "component over budget: Contents/MacOS/cmux is 1000 bytes" in r.stderr, r.stderr
    assert "app over budget: 4600 bytes" in r.stderr, r.stderr
    assert "DMG over budget: x.dmg is 50 bytes" in r.stderr, r.stderr


def test_dmg_cap_without_dmg_fails(tmp: Path) -> None:
    app = make_app(tmp)
    b = budget(tmp, dmg_max_bytes=10)
    r = run("check", str(app), "--budget", str(b), "--variant", "arm64")
    assert r.returncode == 1
    assert "no --dmg" in r.stderr


def test_unknown_variant_fails(tmp: Path) -> None:
    app = make_app(tmp)
    r = run("check", str(app), "--budget", str(budget(tmp)), "--variant", "x86_64")
    assert r.returncode == 1
    assert "no variant 'x86_64'" in r.stderr


def test_real_budget_rejects_the_x86_64_snapshot(tmp: Path) -> None:
    # The checked-in arm64 budget, on an app that is small enough but still
    # carries the Intel V8 snapshot an older nightly-next (50af7da) shipped.
    app = make_app(tmp)
    write(app, f"{CEF}/Versions/A/Resources/v8_context_snapshot.x86_64.bin", 100)
    dmg = tmp / "x.dmg"
    dmg.write_bytes(b"d")
    r = run("check", str(app), "--budget", str(REAL_BUDGET), "--variant", "arm64", "--dmg", str(dmg))
    assert r.returncode == 1
    assert "v8_context_snapshot.x86_64.bin" in r.stderr, r.stderr


def test_summary_names_the_overage_and_the_change_and_exits_0(tmp: Path) -> None:
    # Over budget is reported, not gated: the nightly shows it on every run.
    app = make_app(tmp)
    dmg = tmp / "x.dmg"
    dmg.write_bytes(b"d" * (3 * 1024 * 1024))
    b = budget(tmp, app_max_bytes=5000, dmg_max_bytes=2 * 1024 * 1024)
    out = tmp / "s.json"
    r = run("summary", str(app), "--budget", str(b), "--variant", "arm64", "--dmg", str(dmg),
            "--previous-dmg-bytes", str(2 * 1024 * 1024 + 512 * 1024), "--json", str(out))
    assert r.returncode == 0, r.stderr
    head = r.stdout.splitlines()[0]
    assert head == ("**DMG 3.0 MiB**: 1.0 MiB over its 2.0 MiB cap (arm64); "
                    "+0.5 MiB since the previous nightly (2.5 MiB)."), head
    assert "- DMG over budget: x.dmg" in r.stdout, r.stdout
    data = json.loads(out.read_text())
    assert data["over_budget"] is True
    assert data["dmg_delta_bytes"] == 512 * 1024
    assert data["app_bytes"] == 4600 and data["app_max_bytes"] == 5000


def test_summary_under_budget_without_a_previous_nightly(tmp: Path) -> None:
    app = make_app(tmp)
    dmg = tmp / "x.dmg"
    dmg.write_bytes(b"d" * 10)
    b = budget(tmp, app_max_bytes=5000, dmg_max_bytes=1024 * 1024)
    r = run("summary", str(app), "--budget", str(b), "--variant", "arm64", "--dmg", str(dmg))
    assert r.returncode == 0, r.stderr
    assert "under its 1.0 MiB cap (arm64); no previous nightly to compare." in r.stdout, r.stdout
    assert "Over budget" not in r.stdout, r.stdout


def macho(text: int, unwind: int, symbols: int, strsize: int, exports: int = 0) -> bytes:
    """A minimal arm64 Mach-O: __TEXT with __text and __eh_frame, a symbol table and an export trie."""
    import struct
    sect = lambda name, size: (name.ljust(16, b"\0") + b"__TEXT".ljust(16, b"\0")
                               + struct.pack("<QQIIIIIIII", 0, size, 0, 0, 0, 0, 0, 0, 0, 0))
    seg = struct.pack("<II", 0x19, 72 + 2 * 80) + b"__TEXT".ljust(16, b"\0") + struct.pack(
        "<QQQQiiII", 0, 0, 0, text + unwind, 5, 5, 2, 0) + sect(b"__text", text) + sect(b"__eh_frame", unwind)
    symtab = struct.pack("<IIIIII", 0x2, 24, 0, symbols, 0, strsize)
    trie = struct.pack("<IIII", 0x80000033, 16, 0, exports)  # LC_DYLD_EXPORTS_TRIE
    header = struct.pack("<IiiIIIII", 0xFEEDFACF, 0x0100000C, 0, 2, 3, len(seg) + len(symtab) + len(trie), 0, 0)
    body = header + seg + symtab + trie
    return body + b"\0" * (text + unwind + symbols * 16 + strsize + exports)


def test_tree_splits_binaries_kinds_and_duplicates(tmp: Path) -> None:
    app = make_app(tmp)
    (app / "Contents/Resources/bin/cmux").write_bytes(macho(text=4000, unwind=1000, symbols=10, strsize=40, exports=300))
    for page in ("a", "b"):
        write(app, f"Contents/Resources/pages/{page}/vendor.js", 2048)
    write(app, "Contents/Resources/fr.lproj/Localizable.strings", 300)
    write(app, "Contents/Resources/fonts/x.woff2", 50)
    out = tmp / "t.json"
    r = run("tree", str(app), "--json", str(out), "--jobs", "2")
    assert r.returncode == 0, r.stderr
    data = json.loads(out.read_text())
    cmux = next(b for b in data["binaries"] if b["path"] == "Contents/Resources/bin/cmux")
    assert cmux["parts"]["code and data"] == 4000 and cmux["parts"]["unwind tables"] == 1000, cmux
    assert cmux["parts"]["symbols"] == 10 * 16 + 40, cmux
    assert cmux["parts"]["export trie"] == 300, cmux
    assert sum(cmux["parts"].values()) == cmux["bytes"], cmux
    kinds = {k["kind"]: k["bytes"] for k in data["kinds"]}
    assert kinds["JS"] == 4096 and kinds["localizations"] == 300 and kinds["fonts"] == 50, kinds
    dup = data["duplicates"]
    assert dup["extra_bytes"] == 2048, dup  # the second vendor.js
    assert any(g["paths"] == ["Contents/Resources/pages/a/vendor.js", "Contents/Resources/pages/b/vendor.js"]
               for g in dup["groups"]), dup
    assert data["app_bytes"] == sum(c["bytes"] for c in data["components"])
    assert 0 < data["dmg_estimate_bytes"] < data["app_bytes"], data["dmg_estimate_bytes"]
    assert "| `Contents/Resources/bin/cmux` |" in r.stdout, r.stdout
    assert "| Symbols | Exports | Signature |" in r.stdout, r.stdout


def fat(slices: list[bytes], wide: bool) -> bytes:
    """A fat Mach-O (FAT_MAGIC, or FAT_MAGIC_64 when wide) with each slice at a 4 KiB boundary."""
    import struct
    entry = 32 if wide else 20
    off = 4096
    archs, body = b"", b""
    for sl in slices:
        if wide:
            archs += struct.pack(">IIQQII", 0x0100000C, 0, off, len(sl), 12, 0)
        else:
            archs += struct.pack(">IIIII", 0x0100000C, 0, off, len(sl), 12)
        pad = -len(sl) % 4096
        body += sl + b"\0" * pad
        off += len(sl) + pad
    head = struct.pack(">II", 0xCAFEBABF if wide else 0xCAFEBABE, len(slices)) + archs
    assert len(head) == 8 + entry * len(slices)
    return head + b"\0" * (4096 - len(head)) + body


def test_tree_counts_fat_headers_and_padding(tmp: Path) -> None:
    app = make_app(tmp)
    sl = macho(text=1000, unwind=200, symbols=2, strsize=8)
    for name, wide in (("fat32", False), ("fat64", True)):
        (app / f"Contents/MacOS/{name}").write_bytes(fat([sl, sl], wide))
    # A Java class file starts 0xCAFEBABE too; its version (52) is no fat slice count.
    (app / "Contents/Resources/Thing.class").write_bytes(bytes.fromhex("cafebabe00000034") + b"\0" * 56)
    out = tmp / "t.json"
    r = run("tree", str(app), "--json", str(out), "--jobs", "1")
    assert r.returncode == 0, r.stderr
    data = json.loads(out.read_text())
    for name in ("fat32", "fat64"):
        b = next(x for x in data["binaries"] if x["path"] == f"Contents/MacOS/{name}")
        assert b["parts"]["code and data"] == 2000 and b["parts"]["unwind tables"] == 400, b
        assert sum(b["parts"].values()) == b["bytes"], b  # the fat header and padding are counted
    assert not any(x["path"].endswith("Thing.class") for x in data["binaries"]), data["binaries"]


def symbol_map(functions: list[tuple[str, int]]) -> bytes:
    """A cmux-symbols.bin (write-app-symbol-map.py's format) of (name, size) functions, in order."""
    def leb(n: int) -> bytes:
        out = bytearray()
        while True:
            byte, n = n & 0x7F, n >> 7
            out.append(byte | (0x80 if n else 0))
            if not n:
                return bytes(out)
    names = [name for name, _ in functions] + [""]
    deltas, previous, at = [], 0, 0x1000
    for _, size in functions + [("", 0)]:
        deltas.append(leb(at - previous))
        previous, at = at, at + size
    payload = struct.pack("<I", len(names)) + b"".join(deltas) + b"\0".join(n.encode() for n in names)
    raw = zlib.compressobj(9, zlib.DEFLATED, -15)
    body = raw.compress(payload) + raw.flush()
    return b"CMXSYM1\0" + struct.pack("<I", 1) + b"\x11" * 16 + struct.pack("<I", len(body)) + body


def test_tree_splits_the_app_code_by_language(tmp: Path) -> None:
    app = make_app(tmp)
    (app / "Contents/Info.plist").write_bytes(plistlib.dumps({"CFBundleExecutable": "cmux"}))
    # Names as write-app-symbol-map.py stores them: Mach-O's leading underscore dropped, so
    # `__ZN...` (C++ and legacy Rust) and `__RN...` (Rust v0) read `_ZN...` and `_RN...`, and
    # `_$s...` (Swift) reads `$s...`. These are the forms in nightly 4328833946401's map.
    (app / "Contents/Resources/cmux-symbols.bin").write_bytes(symbol_map([
        ("$s10CmuxNextApp4mainyyF", 700),
        ("_ZN4core3fmt5write17h0123456789abcdefE", 200),
        ("_RNvCsfLfy6EI15iL_7___rustc12___rust_alloc", 50),
        ("cmux_layout_reducer_apply", 30),
        ("ghostty_surface_new", 40),
        ("_ZN11spirv_cross8Compiler4compileEv", 25),
        ("sqlite3_prepare_v2", 15),
        ("objectdestroyTm", 10),
    ]))
    out = tmp / "t.json"
    r = run("tree", str(app), "--json", str(out), "--jobs", "1")
    assert r.returncode == 0, r.stderr
    lang = json.loads(out.read_text())["code_by_language"]
    # No CmuxNextApp.framework: a live code build links the code into the executable.
    assert lang["binary"] == "Contents/MacOS/cmux", lang
    assert lang["bytes"] == {"Swift": 710, "Rust": 280, "Zig": 40, "C++": 25, "C and other": 15}, lang["bytes"]
    assert "| Swift | 0.0 | 66.4% |" in r.stdout, r.stdout


def test_tree_names_the_framework_that_holds_the_app_code(tmp: Path) -> None:
    # The release app's code is CmuxNextApp.framework behind a stub executable (CMUX-629).
    app = make_app(tmp)
    fw = "Contents/Frameworks/CmuxNextApp.framework"
    write(app, f"{fw}/Versions/A/CmuxNextApp", 900)
    os.symlink("A", app / fw / "Versions/Current")
    os.symlink("Versions/Current/CmuxNextApp", app / fw / "CmuxNextApp")
    (app / "Contents/Resources/cmux-symbols.bin").write_bytes(symbol_map([("$s10CmuxNextApp4mainyyF", 700)]))
    out = tmp / "t.json"
    r = run("tree", str(app), "--json", str(out), "--jobs", "1")
    assert r.returncode == 0, r.stderr
    t = json.loads(out.read_text())
    assert t["code_by_language"]["binary"] == f"{fw}/Versions/A/CmuxNextApp", t["code_by_language"]
    sizes = {c["component"]: c["bytes"] for c in t["components"]}
    assert sizes[fw] == 900 and sizes["Contents/MacOS/cmux"] == 1000, sizes


def test_real_budget_caps_the_stub_executable_and_the_framework(tmp: Path) -> None:
    # The code moved into the framework: an executable that grows back to the app's size fails.
    for variant in ("arm64", "arm64-cef-on-demand"):
        caps = json.loads(REAL_BUDGET.read_text())["variants"][variant]["components"]
        assert caps["Contents/MacOS/cmux"] <= 1_000_000, (variant, caps)
        assert caps["Contents/Frameworks/CmuxNextApp.framework"] >= 100_000_000, (variant, caps)


def symbol_map_v3(functions: list[tuple[str, int]]) -> bytes:
    """A CMXSYM3 (XZ/LZMA + shared-prefix) symbol map matching write-app-symbol-map.py."""
    def leb(n: int) -> bytes:
        out = bytearray()
        while True:
            byte, n = n & 0x7F, n >> 7
            out.append(byte | (0x80 if n else 0))
            if not n:
                return bytes(out)

    deltas, names, at, previous = [], [], 0x1000, 0
    for name, size in functions + [("", 0)]:
        names.append(name.encode())
        deltas.append(leb(at - previous))
        previous, at = at, at + size
    shared, rests, prev = bytearray(), bytearray(), b""
    for name in names:
        n = 0
        while n < min(len(name), len(prev), 255) and name[n] == prev[n]:
            n += 1
        shared.append(n)
        rests += name[n:] + b"\0"
        prev = name
    payload = struct.pack("<I", len(names)) + b"".join(deltas) + bytes(shared) + bytes(rests)
    body = lzma.compress(payload, format=lzma.FORMAT_XZ, preset=6)
    return b"CMXSYM3\0" + struct.pack("<I", 1) + b"\x11" * 16 + struct.pack("<I", len(body)) + body


def test_tree_decodes_cmxsym3_lzma_symbol_map(tmp: Path) -> None:
    app = make_app(tmp)
    (app / "Contents/Info.plist").write_bytes(plistlib.dumps({"CFBundleExecutable": "cmux"}))
    (app / "Contents/Resources/cmux-symbols.bin").write_bytes(symbol_map_v3([
        ("$s10CmuxNextApp4mainyyF", 700),
        ("$s10CmuxNextApp5startyyF", 300),
        ("_RNvCsfLfy6EI15iL_7___rustc12___rust_alloc", 50),
    ]))
    out = tmp / "t3.json"
    r = run("tree", str(app), "--json", str(out), "--jobs", "1")
    assert r.returncode == 0, r.stderr
    t = json.loads(out.read_text())
    assert t["code_by_language"]["bytes"]["Swift"] == 1000, t["code_by_language"]
    assert t["code_by_language"]["bytes"]["Rust"] == 50, t["code_by_language"]


def test_tree_without_a_symbol_map_has_no_language_split(tmp: Path) -> None:
    app = make_app(tmp)
    (app / "Contents/Resources/cmux-symbols.bin").write_bytes(b"CMXSYM1\0garbage")
    out = tmp / "t.json"
    r = run("tree", str(app), "--json", str(out), "--jobs", "1")
    assert r.returncode == 0, r.stderr
    assert "code_by_language" not in json.loads(out.read_text())


def test_breakdown_puts_every_file_in_one_category(tmp: Path) -> None:
    app = make_app(tmp)
    (app / "Contents/Resources/bin/cmux").write_bytes(macho(text=4000, unwind=1000, symbols=10, strsize=40))
    (app / "Contents/Resources/bin/cmux-mobile-host").write_bytes(macho(text=900, unwind=100, symbols=1, strsize=4))
    write(app, "Contents/Frameworks/cmux Helper (GPU).app/Contents/MacOS/cmux Helper (GPU)", 70)
    write(app, "Contents/Frameworks/WebRTC.framework/Versions/A/WebRTC", 80)
    write(app, "Contents/Frameworks/CmuxNextApp.framework/Versions/A/CmuxNextApp", 600)
    write(app, "Contents/Helpers/cmux-remote-browser-host.app/Contents/Info.plist", 5)
    write(app, "Contents/Resources/CmuxNext_CmuxNextPages.bundle/home.html", 2048)
    write(app, "Contents/Resources/markdown-viewer/index.js", 2048)  # identical to home.html
    write(app, "Contents/Resources/fr.lproj/Localizable.strings", 300)
    write(app, "Contents/Resources/Extensions/ublock/js/a.js", 30)
    out = tmp / "b.json"
    r = run("breakdown", str(app), "--json", str(out), "--jobs", "2")
    assert r.returncode == 0, r.stderr
    b = json.loads(out.read_text())
    cats = {c["key"]: c["bytes"] for c in b["categories"]}
    assert cats["cef"] == 3100 + 70, cats
    assert cats["cmux_tui"] == len((app / "Contents/Resources/bin/cmux").read_bytes()), cats
    assert cats["swift_app"] == 1000 + 600, cats
    assert cats["other_executables"] == len((app / "Contents/Resources/bin/cmux-mobile-host").read_bytes()) + 5, cats
    assert cats["other_frameworks"] == 80, cats
    assert cats["webviews"] == 4096, cats
    assert cats["assets"] == 330, cats
    assert sum(cats.values()) == b["app_bytes"], (cats, b["app_bytes"])
    assert b["symbols_bytes"] == 10 * 16 + 40 + 16 + 4, b
    assert b["unwind_bytes"] == 1100, b
    assert b["duplicate_extra_bytes"] == 2048, b
    assert "| CEF (Chromium framework and its helper apps) |" in r.stdout, r.stdout


def test_breakdown_reports_first_use_pack_downloads(tmp: Path) -> None:
    app = make_app(tmp)
    dmg = tmp / "nightly.dmg"
    dmg.write_bytes(b"x" * 100)
    resources = app / "Contents/Resources"
    (resources / "tool-packs.json").write_text(json.dumps({
        "version": 1, "tools": {"cmux-cloud-v2-bridge": {"size": 30_375_426, "file_size": 89_087_552},
                               "cmux-mobile-host": {"size": 5_000_000}}}))
    (resources / "language-packs.json").write_text(json.dumps({
        "version": 1, "packs": {"de": {"size": 1_000_000}, "fr": {"size": 500_000}}}))
    out = tmp / "breakdown.json"
    r = run("breakdown", str(app), "--dmg", str(dmg), "--json", str(out), "--jobs", "1")
    assert r.returncode == 0, r.stderr
    b = json.loads(out.read_text())
    assert b["dmg_bytes"] == 100, b
    assert b["deferred_downloads"]["tools"] == {
        "status": "ok", "bytes": 35_375_426,
        "packs": {"cmux-cloud-v2-bridge": 30_375_426, "cmux-mobile-host": 5_000_000}}, b
    assert b["deferred_downloads"]["languages"]["bytes"] == 1_500_000, b
    assert b["dmg_plus_tools_bytes"] == 35_375_526, b
    assert b["dmg_plus_all_packs_bytes"] == 36_875_526, b
    assert b["app_bytes"] == sum(c["bytes"] for c in b["categories"]), b
    assert "DMG + all pinned tool packs: 35.4 MB" in r.stdout, r.stdout


def test_breakdown_distinguishes_missing_and_invalid_pins(tmp: Path) -> None:
    app = make_app(tmp)
    dmg = tmp / "nightly.dmg"
    dmg.write_bytes(b"x" * 100)
    out = tmp / "breakdown.json"
    r = run("breakdown", str(app), "--dmg", str(dmg), "--json", str(out), "--jobs", "1")
    assert r.returncode == 0, r.stderr
    b = json.loads(out.read_text())
    assert b["deferred_downloads"]["tools"] == {"status": "absent", "bytes": 0, "packs": {}}, b
    assert b["dmg_plus_all_packs_bytes"] == 100, b

    resources = app / "Contents/Resources"
    (resources / "tool-packs.json").write_text(json.dumps({
        "version": 1, "tools": {"bad": {"size": True}}}))
    (resources / "language-packs.json").write_text("{bad")
    r = run("breakdown", str(app), "--dmg", str(dmg), "--json", str(out), "--jobs", "1")
    assert r.returncode == 0, r.stderr
    b = json.loads(out.read_text())
    assert b["deferred_downloads"]["tools"]["status"] == "invalid", b
    assert b["deferred_downloads"]["tools"]["bytes"] is None, b
    assert b["deferred_downloads"]["languages"]["status"] == "invalid", b
    assert "dmg_plus_tools_bytes" not in b and "dmg_plus_all_packs_bytes" not in b, b
    assert "unknown (invalid pin)" in r.stdout, r.stdout


def test_diff_ranks_growers_and_counts_added_and_removed_rows(tmp: Path) -> None:
    old, new = tmp / "old.app", tmp / "new.app"
    for app, sizes in ((old, {"Contents/MacOS/cmux": 1000, "Contents/Resources/gone.bin": 700, "Contents/Resources/same.bin": 50,
                              "Contents/Resources/pages/chunk-AAAAAAAA.js": 300}),
                       (new, {"Contents/MacOS/cmux": 1500, "Contents/Resources/fresh.bin": 900, "Contents/Resources/same.bin": 50,
                              "Contents/Resources/pages/chunk-BBBBBBBB.js": 340})):
        for rel, n in sizes.items():
            write(app, rel, n)
    r = run("diff", str(old), str(new), "--top", "2", "--json", str(tmp / "d.json"))
    assert r.returncode == 0, r.stderr
    d = json.loads((tmp / "d.json").read_text())
    assert d["delta"] == (1500 + 900 + 50 + 340) - (1000 + 700 + 50 + 300), d
    assert [(g["path"], g["delta"], g["status"]) for g in d["growers"]] == [
        ("Contents/Resources/fresh.bin", 900, "added"), ("Contents/MacOS/cmux", 500, "changed")], d["growers"]
    assert [(g["path"], g["delta"]) for g in d["shrinkers"]] == [("Contents/Resources/gone.bin", -700)], d["shrinkers"]
    assert "same.bin" not in r.stdout, r.stdout
    # A renamed content hash is one changed row, not a removed row and an added one.
    r = run("diff", str(old), str(new))
    assert "| `Contents/Resources/pages/chunk-*.js` | 0.00 | 0.00 | +0.00 MB |" in r.stdout, r.stdout
    assert "(removed)" in r.stdout and "(added)" in r.stdout, r.stdout


def test_diff_ranks_code_by_swift_module_and_rust_crate(tmp: Path) -> None:
    # One app code file row hides which module grew; the symbol map names it.
    old, new = tmp / "old.app", tmp / "new.app"
    for app, functions in ((old, [("$s7SidebarAAV4bodyyF", 100), ("$s6Daemon5startyyF", 300),
                                  ("_ZN5serde2de4read17h0123456789abcdefE", 50), ("$sSa6appendyyxF", 20)]),
                           (new, [("$s7SidebarAAV4bodyyF", 400), ("$s6Daemon5startyyF", 250),
                                  ("_ZN5serde2de4read17h0123456789abcdefE", 50), ("$sSa6appendyyxF", 90),
                                  ("_RNvCsfLfy6EI15iL_7___rustc12___rust_alloc", 30), ("cmux_app_new", 5)])):
        write(app, "Contents/MacOS/cmux", 1000)
        write(app, "Contents/Resources/cmux-symbols.bin", 0)
        (app / "Contents/Resources/cmux-symbols.bin").write_bytes(symbol_map(functions))
    assert run("files", str(new), "--json", str(tmp / "n.json")).returncode == 0
    mods = json.loads((tmp / "n.json").read_text())["code_modules"]
    assert mods == {"Rust __rustc": 30, "Rust (C ABI exports)": 5, "Rust serde": 50, "Swift Daemon": 250,
                    "Swift Sidebar": 400, "Swift (generic and standard library)": 90}, mods
    r = run("diff", str(old), str(tmp / "n.json"), "--json", str(tmp / "d.json"))
    assert r.returncode == 0, r.stderr
    d = json.loads((tmp / "d.json").read_text())
    assert [(g["module"], g["delta"]) for g in d["module_growers"]] == [
        ("Swift Sidebar", 300), ("Swift (generic and standard library)", 70), ("Rust __rustc", 30),
        ("Rust (C ABI exports)", 5)], d["module_growers"]
    assert [(g["module"], g["delta"]) for g in d["module_shrinkers"]] == [("Swift Daemon", -50)], d
    assert "| `Swift Sidebar` | 0.00 | 0.00 | +0.00 MB |" in r.stdout, r.stdout
    ann = json.loads(run("diff", str(old), str(new), "--annotation").stdout.replace("%25", "%"))
    assert ann["module_growers"][0] == ["Swift Sidebar", 300] and ann["module_shrinkers"] == [["Swift Daemon", -50]], ann
    # An app with no symbol map has no module rows, and the diff still works.
    (old / "Contents/Resources/cmux-symbols.bin").unlink()
    d = json.loads((tmp / "d.json").read_text()) if run("diff", str(old), str(new), "--json", str(tmp / "d.json")).returncode == 0 else {}
    assert d["module_growers"] == [] and d["has_code_modules"] is False, d


def test_diff_reads_files_json_plain_and_gzipped(tmp: Path) -> None:
    a, b = tmp / "a.app", tmp / "b.app"
    write(a, "Contents/MacOS/cmux", 100)
    write(b, "Contents/MacOS/cmux", 160)
    write(b, "Contents/Resources/new.bin", 40)
    assert run("files", str(a), "--json", str(tmp / "a.json")).returncode == 0
    assert run("files", str(b), "--json", str(tmp / "b.json.gz")).returncode == 0
    assert run("files", str(b), "--json", str(tmp / "b2.json.gz")).returncode == 0
    assert (tmp / "b.json.gz").read_bytes() == (tmp / "b2.json.gz").read_bytes(), "the same app gives the same bytes"
    r = run("diff", str(tmp / "a.json"), str(tmp / "b.json.gz"), "--annotation")
    assert r.returncode == 0, r.stderr
    assert "\n" not in r.stdout.strip() and "%" not in r.stdout.replace("%25", ""), r.stdout
    ann = json.loads(r.stdout.replace("%25", "%"))
    assert ann["delta"] == 100 and ann["growers"] == [["Contents/MacOS/cmux", 60], ["Contents/Resources/new.bin", 40]], ann
    assert ann["shrinkers"] == [], ann


def test_diff_compares_terminal_code_only_with_both_terminal_maps(tmp: Path) -> None:
    old, new = tmp / "old.app", tmp / "new.app"
    for app, app_size, terminal_size in ((old, 100, 300), (new, 200, 500)):
        symbol = "_ZN5serde2de4read17h0123456789abcdefE"
        write(app, "Contents/Resources/cmux-symbols.bin", 0)
        (app / "Contents/Resources/cmux-symbols.bin").write_bytes(symbol_map([(symbol, app_size)]))
        (app / "Contents/Resources/cmux-tui-symbols.bin").write_bytes(symbol_map([
            (symbol + ".llvm.123", terminal_size),
            ("_ZN7_$LT$T$4read17h0123456789abcdefE.llvm.456", terminal_size),
            ("_ZN7simdutf5arm643detectEv", 40),
        ]))

    result = run("files", str(new), "--json", str(tmp / "terminal.json"))
    assert result.returncode == 0, result.stderr
    modules = json.loads((tmp / "terminal.json").read_text())["terminal_code_modules"]
    assert modules == {"C++": 40, "Rust (qualified symbols)": 500, "Rust serde": 500}, modules
    result = run("diff", str(old), str(new), "--annotation")
    assert result.returncode == 0, result.stderr
    rows = json.loads(result.stdout)["module_growers"]
    assert rows == [["Terminal CLI / Rust (qualified symbols)", 200], ["Terminal CLI / Rust serde", 200],
                    ["Rust serde", 100]], rows

    (old / "Contents/Resources/cmux-tui-symbols.bin").unlink()
    result = run("diff", str(old), str(new), "--annotation")
    assert result.returncode == 0, result.stderr
    rows = json.loads(result.stdout)["module_growers"]
    assert rows == [["Rust serde", 100]], rows


def test_diff_of_identical_apps_and_of_a_non_manifest(tmp: Path) -> None:
    a = tmp / "a.app"
    write(a, "Contents/MacOS/cmux", 100)
    r = run("diff", str(a), str(a))
    assert r.returncode == 0 and "No file changed size." in r.stdout, r.stdout
    (tmp / "bad.json").write_text("{}")
    r = run("diff", str(tmp / "bad.json"), str(a))
    assert r.returncode != 0 and "not a `files` JSON" in r.stderr, r.stderr


def main() -> int:
    tests = [v for k, v in sorted(globals().items()) if k.startswith("test_")]
    failed = 0
    for t in tests:
        with tempfile.TemporaryDirectory() as d:
            try:
                t(Path(d))
                print(f"ok {t.__name__}")
            except AssertionError as e:
                failed += 1
                print(f"FAIL {t.__name__}: {e}")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
