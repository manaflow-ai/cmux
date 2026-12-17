#!/usr/bin/env python3
"""Convert a Swift index store (what Xcode writes while it builds) into a SCIP index.

    swift_scip.py STORE ROOT OUT.scip.gz [--meta META.json] [--lib libIndexStore.dylib]
    swift_scip.py check OUT.scip.gz      read it back: counts, and a few calls found through enclosing ranges

STORE is a DerivedData's Index.noindex/DataStore, ROOT the checkout it was built from. Every record whose source file
is under ROOT (and outside DerivedData, .build and SwiftPM checkouts) becomes one SCIP document: the definitions and
references of symbols defined in ROOT, plus references to C symbols (the Rust FFI headers the Swift code calls).

The index store reads through libIndexStore's C API (ctypes, no build step), and SCIP is written by hand
(scip.proto, no protobuf package), so the converter runs on any fleet Mac with Xcode and nothing else.

Callers and callees: the index store says which function each reference sits in (the calledBy/containedBy
relations). SCIP has no such field, so each function's definition gets an `enclosing_range` from its name to the
last reference inside it; a SCIP reader then finds a reference's caller as the innermost enclosing range around it
(how scip-typescript and rust-analyzer output is read). Overrides and conformances become `is_implementation`
relationships. Each symbol's documentation carries its USR (`usr: s:...`) so a reader can map back to SourceKit.

Symbols: `scip-swift swift cmux . Module/Type#member.`; a function is `name().`, and two functions with one base
name in one parent are told apart by their argument labels (`move(to_by).`, then a hash of the USR if still equal).
"""
from __future__ import annotations

import argparse
import ctypes
import gzip
import hashlib
import json
import os
import signal
import subprocess
import sys
import time
from pathlib import Path

# indexstore.h symbol roles
DECLARATION, DEFINITION, REFERENCE, READ, WRITE, CALL = 1 << 0, 1 << 1, 1 << 2, 1 << 3, 1 << 4, 1 << 5
IMPLICIT = 1 << 8
REL_CHILDOF, REL_BASEOF, REL_OVERRIDEOF = 1 << 9, 1 << 10, 1 << 11
REL_CALLEDBY, REL_EXTENDEDBY, REL_ACCESSOROF, REL_CONTAINEDBY = 1 << 13, 1 << 14, 1 << 15, 1 << 16
DEP_RECORD = 2
LANG_SWIFT = 100

# indexstore_symbol_kind_t -> (SCIP SymbolInformation.Kind, descriptor suffix)
TYPE, TERM, METHOD, NAMESPACE, PARAM = "#", ".", "()", "/", "param"
KINDS = {
    1: (29, NAMESPACE),   # module
    2: (30, NAMESPACE),   # namespace
    4: (25, TERM),        # macro
    5: (11, TYPE),        # enum
    6: (49, TYPE),        # struct
    7: (7, TYPE),         # class
    8: (42, TYPE),        # protocol
    9: (0, TYPE),         # extension (folded into the extended type)
    10: (59, TYPE),       # union
    11: (55, TYPE),       # typealias
    12: (17, METHOD),     # function
    13: (61, TERM),       # variable
    14: (15, TERM),       # field
    15: (12, TERM),       # enum constant
    16: (26, METHOD),     # instance method
    17: (26, METHOD),     # class method
    18: (26, METHOD),     # static method
    19: (41, TERM),       # instance property
    20: (41, TERM),       # class property
    21: (41, TERM),       # static property
    22: (9, METHOD),      # constructor
    23: (26, METHOD),     # destructor
    24: (26, METHOD),     # conversion function
    25: (37, PARAM),      # parameter
}
SKIP_DIRS = ("/DerivedData/", "/.build/", "/SourcePackages/", "/Index.noindex/", "/.swiftpm/")


class StringRef(ctypes.Structure):
    _fields_ = [("data", ctypes.c_void_p), ("length", ctypes.c_size_t)]  # not NUL-terminated

    def text(self) -> str:
        if not self.data or not self.length:
            return ""
        return ctypes.string_at(self.data, self.length).decode("utf-8", "replace")


APPLIER = ctypes.CFUNCTYPE(ctypes.c_bool, ctypes.c_void_p, ctypes.c_void_p)


def find_lib() -> str:
    candidates = [os.environ.get("CMUX_INDEXSTORE_LIB", "")]
    try:
        dev = subprocess.run(["xcode-select", "-p"], capture_output=True, text=True, timeout=30).stdout.strip()
        candidates.append(f"{dev}/Toolchains/XcodeDefault.xctoolchain/usr/lib/libIndexStore.dylib")
    except (OSError, subprocess.SubprocessError):
        pass
    try:
        swift = subprocess.run(["xcrun", "--find", "swift"], capture_output=True, text=True, timeout=30).stdout.strip()
        if swift:
            candidates.append(str(Path(swift).resolve().parent.parent / "lib" / "libIndexStore.dylib"))
    except (OSError, subprocess.SubprocessError):
        pass
    candidates.append("/usr/lib/libIndexStore.so")
    for c in candidates:
        if c and Path(c).exists():
            return c
    raise SystemExit("swift_scip: no libIndexStore found (CMUX_INDEXSTORE_LIB=PATH names one)")


class IndexStore:
    def __init__(self, lib_path: str, store: Path):
        L = self.L = ctypes.CDLL(lib_path)
        vp, sr = ctypes.c_void_p, StringRef
        for name, res, args in [
            ("indexstore_store_create", vp, [ctypes.c_char_p, ctypes.POINTER(vp)]),
            ("indexstore_error_get_description", ctypes.c_char_p, [vp]),
            ("indexstore_unit_reader_create", vp, [vp, ctypes.c_char_p, ctypes.POINTER(vp)]),
            ("indexstore_unit_reader_dispose", None, [vp]),
            ("indexstore_unit_reader_get_module_name", sr, [vp]),
            ("indexstore_unit_reader_get_main_file", sr, [vp]),
            ("indexstore_unit_reader_is_system_unit", ctypes.c_bool, [vp]),
            ("indexstore_unit_reader_dependencies_apply_f", ctypes.c_bool, [vp, vp, APPLIER]),
            ("indexstore_unit_dependency_get_kind", ctypes.c_int, [vp]),
            ("indexstore_unit_dependency_get_filepath", sr, [vp]),
            ("indexstore_unit_dependency_get_name", sr, [vp]),
            ("indexstore_record_reader_create", vp, [vp, ctypes.c_char_p, ctypes.POINTER(vp)]),
            ("indexstore_record_reader_dispose", None, [vp]),
            ("indexstore_record_reader_occurrences_apply_f", ctypes.c_bool, [vp, vp, APPLIER]),
            ("indexstore_occurrence_get_symbol", vp, [vp]),
            ("indexstore_occurrence_get_roles", ctypes.c_uint64, [vp]),
            ("indexstore_occurrence_get_line_col", None, [vp, ctypes.POINTER(ctypes.c_uint), ctypes.POINTER(ctypes.c_uint)]),
            ("indexstore_occurrence_relations_apply_f", ctypes.c_bool, [vp, vp, APPLIER]),
            ("indexstore_symbol_relation_get_roles", ctypes.c_uint64, [vp]),
            ("indexstore_symbol_relation_get_symbol", vp, [vp]),
            ("indexstore_symbol_get_kind", ctypes.c_int, [vp]),
            ("indexstore_symbol_get_language", ctypes.c_int, [vp]),
            ("indexstore_symbol_get_name", sr, [vp]),
            ("indexstore_symbol_get_usr", sr, [vp]),
        ]:
            fn = getattr(L, name)
            fn.restype, fn.argtypes = res, args
        err = vp()
        self.store = L.indexstore_store_create(str(store).encode(), ctypes.byref(err))
        if not self.store:
            raise SystemExit(f"swift_scip: cannot open {store}: {self.error(err)}")
        self.path = store

    def error(self, err) -> str:
        return (self.L.indexstore_error_get_description(err) or b"?").decode() if err else "?"

    def unit_names(self) -> list[str]:
        names = []
        for units in sorted(self.path.glob("v*/units")):
            names += sorted(p.name for p in units.iterdir() if not p.name.startswith("."))
        return names

    def unit(self, name: str):
        """(module, is_system, [(record name, source path)]) of one unit, or None."""
        L, err = self.L, ctypes.c_void_p()
        reader = L.indexstore_unit_reader_create(self.store, name.encode(), ctypes.byref(err))
        if not reader:
            return None
        try:
            module = L.indexstore_unit_reader_get_module_name(reader).text()
            system = bool(L.indexstore_unit_reader_is_system_unit(reader))
            records = []

            def each(_ctx, dep):
                if L.indexstore_unit_dependency_get_kind(dep) == DEP_RECORD:
                    records.append((L.indexstore_unit_dependency_get_name(dep).text(),
                                    L.indexstore_unit_dependency_get_filepath(dep).text()))
                return True

            L.indexstore_unit_reader_dependencies_apply_f(reader, None, APPLIER(each))
            return module, system, records
        finally:
            L.indexstore_unit_reader_dispose(reader)

    def occurrences(self, record: str, symbols: dict):
        """[(line, col, usr, roles, [(rel roles, rel usr)])] of one record; symbols[usr] = (name, kind, lang)."""
        L, err = self.L, ctypes.c_void_p()
        reader = L.indexstore_record_reader_create(self.store, record.encode(), ctypes.byref(err))
        if not reader:
            return None
        out, usr_of = [], {}
        line, col = ctypes.c_uint(), ctypes.c_uint()

        def usr(sym) -> str:
            u = usr_of.get(sym)
            if u is None:
                u = usr_of[sym] = L.indexstore_symbol_get_usr(sym).text()
                if u and u not in symbols:
                    symbols[u] = (L.indexstore_symbol_get_name(sym).text(), L.indexstore_symbol_get_kind(sym),
                                  L.indexstore_symbol_get_language(sym))
            return u

        def each(_ctx, occ):
            roles = L.indexstore_occurrence_get_roles(occ)
            if roles & IMPLICIT:
                return True
            u = usr(L.indexstore_occurrence_get_symbol(occ))
            if not u:
                return True
            L.indexstore_occurrence_get_line_col(occ, ctypes.byref(line), ctypes.byref(col))
            rels = []

            def rel(_c, r):
                rels.append((L.indexstore_symbol_relation_get_roles(r), usr(L.indexstore_symbol_relation_get_symbol(r))))
                return True

            if roles & ~0xFF:  # any relation bit
                L.indexstore_occurrence_relations_apply_f(occ, None, APPLIER(rel))
            out.append((line.value, col.value, u, roles, rels))
            return True

        try:
            L.indexstore_record_reader_occurrences_apply_f(reader, None, APPLIER(each))
        finally:
            L.indexstore_record_reader_dispose(reader)
        return out


# --- SCIP (scip.proto) writer -------------------------------------------------------------------------------------

def _varint(n: int) -> bytes:
    n &= (1 << 64) - 1
    out = bytearray()
    while True:
        b = n & 0x7F
        n >>= 7
        if n:
            out.append(b | 0x80)
        else:
            out.append(b)
            return bytes(out)


def _ld(field: int, payload: bytes) -> bytes:
    return _varint(field << 3 | 2) + _varint(len(payload)) + payload


def _str(field: int, s: str) -> bytes:
    return _ld(field, s.encode("utf-8")) if s else b""


def _int(field: int, n: int) -> bytes:
    return _varint(field << 3) + _varint(n) if n else b""


def _packed(field: int, values) -> bytes:
    return _ld(field, b"".join(_varint(v) for v in values))


def _ident(name: str) -> str:
    if name and all(c.isalnum() or c in "_+-$" for c in name) and name.isascii():
        return name
    return "`" + name.replace("`", "``") + "`"


def base_name(name: str) -> str:
    return name.split("(", 1)[0] or name


def labels(name: str) -> str:
    inner = name[name.find("(") + 1:name.rfind(")")] if "(" in name else ""
    return "_".join(p if p else "_" for p in inner.split(":")[:-1]) or "_"


def convert(store: IndexStore, root: Path, log=print) -> tuple[bytes, dict]:
    started = time.monotonic()
    root_s = str(root.resolve()) + "/"
    symbols: dict[str, tuple[str, int, int]] = {}
    files: dict[str, dict] = {}   # relpath -> {"module": str, "occ": set}
    seen_records = set()
    units = store.unit_names()
    for name in units:
        unit = store.unit(name)
        if not unit:
            continue
        module, system, records = unit
        if system:
            continue
        for record, path in records:
            if record in seen_records or not path:
                continue
            real = os.path.realpath(path)
            if not real.startswith(root_s) or any(d in real for d in SKIP_DIRS):
                continue
            seen_records.add(record)
            occ = store.occurrences(record, symbols)
            if occ is None:
                continue
            rel = real[len(root_s):]
            entry = files.setdefault(rel, {"module": module, "occ": {}})
            for o in occ:
                if o[3] & IMPLICIT:
                    continue
                entry["occ"].setdefault((o[0], o[1], o[2], o[3]), o)
    read_s = time.monotonic() - started
    log(f"swift_scip: {len(units)} units, {len(seen_records)} records, {len(files)} files read in {read_s:.1f} s")

    # Where each symbol is defined, its parent, the type an extension extends, and its implementations.
    defined_in: dict[str, str] = {}
    parent: dict[str, str] = {}
    extends: dict[str, str] = {}
    implements: dict[str, set] = {}
    contained: dict[tuple[str, str], tuple[int, int]] = {}  # (file, symbol) -> last (line, end col) inside it
    for rel, entry in files.items():
        for (line, col, usr, roles), (_l, _c, _u, _r, rels) in entry["occ"].items():
            if roles & (DEFINITION | DECLARATION):
                defined_in.setdefault(usr, entry["module"])
            for rroles, rusr in rels:
                if rroles & REL_CHILDOF and roles & (DEFINITION | DECLARATION):
                    parent.setdefault(usr, rusr)
                if rroles & REL_ACCESSOROF:
                    parent.setdefault(usr, rusr)
                if rroles & REL_EXTENDEDBY:
                    extends.setdefault(rusr, usr)
                if rroles & REL_OVERRIDEOF:
                    implements.setdefault(usr, set()).add(rusr)
                if rroles & REL_BASEOF:
                    implements.setdefault(rusr, set()).add(usr)
                if rroles & (REL_CALLEDBY | REL_CONTAINEDBY):
                    end = (line, col + len(base_name(symbols.get(usr, ("", 0, 0))[0]).encode()))
                    key = (rel, rusr)
                    if contained.get(key, (-1, -1)) < end:
                        contained[key] = end

    names: dict[str, str] = {}
    taken: set[str] = set()
    siblings: dict[tuple[str, str], int] = {}
    for usr in defined_in:
        name, kind, _lang = symbols.get(usr, ("", 0, 0))
        siblings[(parent.get(usr, ""), base_name(name))] = siblings.get((parent.get(usr, ""), base_name(name)), 0) + 1

    def descriptor(usr: str, depth: int = 0) -> str:
        if usr in names:
            return names[usr]
        name, kind, lang = symbols.get(usr, ("", 0, 0))
        if lang != LANG_SWIFT and usr not in defined_in:
            sym = f"scip-swift c cmux . {_ident(base_name(name) or usr)}{'().' if kind == 12 else '.'}"
            names[usr] = sym
            return sym
        if kind == 9 and usr in extends and depth < 32:
            names[usr] = descriptor(extends[usr], depth + 1)
            return names[usr]
        up = parent.get(usr)
        if up and up in extends:
            up = extends[up]
        prefix = (descriptor(up, depth + 1) if up and up != usr and depth < 32
                  else f"scip-swift swift cmux . {_ident(defined_in.get(usr) or 'external')}/")
        if prefix.endswith(".") and not prefix.endswith("()."):
            prefix = prefix[:-1] + "#"  # a member of a term is still a member: keep the symbol parseable
        suffix = KINDS.get(kind, (0, TERM))[1]
        base = _ident(base_name(name) or "_")
        if suffix == METHOD:
            dis = labels(name) if siblings.get((parent.get(usr, ""), base_name(name)), 0) > 1 else ""
            desc = f"{base}({dis})."
        elif suffix == PARAM:
            desc = f"({base})"
        elif suffix == NAMESPACE:
            desc = f"{base}/"
        else:
            desc = base + suffix
        sym = prefix + desc
        if sym in taken:
            tail = "h" + hashlib.sha1(usr.encode()).hexdigest()[:8]
            sym = prefix + (f"{base}({tail})." if suffix in (METHOD, TERM)
                            else desc.replace(base, _ident(f"{base_name(name)}_{tail}"), 1))
        taken.add(sym)
        names[usr] = sym
        return sym

    docs = []
    n_occ = n_def = 0
    defined_symbols = set()
    for rel in sorted(files):
        entry = files[rel]
        occs, infos = [], {}
        for (line, col, usr, roles), _o in sorted(entry["occ"].items()):
            name, kind, lang = symbols.get(usr, ("", 0, 0))
            if usr not in defined_in and lang == LANG_SWIFT:
                continue  # an SDK or package symbol: no definition in this checkout
            if kind == 9:
                continue  # `extension T`: the reference to T it carries is the occurrence
            sym = descriptor(usr)
            scip_roles = 0
            is_def = bool(roles & (DEFINITION | DECLARATION))
            if is_def:
                scip_roles |= 1
            if roles & WRITE:
                scip_roles |= 4
            if roles & READ:
                scip_roles |= 8
            l0, c0 = max(line - 1, 0), max(col - 1, 0)
            width = len(base_name(name).encode()) or 1
            body = _packed(1, [l0, c0, c0 + width]) + _str(2, sym) + _int(3, scip_roles)
            if is_def and (rel, usr) in contained:
                el, ec = contained[(rel, usr)]
                if (el - 1, ec - 1) > (l0, c0):
                    body += _packed(7, [l0, c0, el - 1, max(ec - 1, 0)])
            occs.append(_ld(2, body))
            n_occ += 1
            if is_def and usr in defined_in and sym not in infos and kind != 9:
                n_def += 1
                defined_symbols.add(usr)
                info = _str(1, sym) + _str(3, f"usr: {usr}")
                for base in sorted(implements.get(usr, ())):
                    if base in defined_in or symbols.get(base, ("", 0, LANG_SWIFT))[2] != LANG_SWIFT:
                        info += _ld(4, _str(1, descriptor(base)) + _int(3, 1))
                info += _int(5, KINDS.get(kind, (0, TERM))[0]) + _str(6, name)
                up = parent.get(usr)
                if up and up in defined_in:
                    info += _str(8, descriptor(extends.get(up, up)))
                infos[sym] = _ld(3, info)
        language = "swift" if rel.endswith(".swift") else "objective-c" if rel.endswith((".m", ".mm", ".h")) else "c"
        docs.append(_ld(2, _str(4, language) + _str(1, rel) + b"".join(occs) + b"".join(infos.values()) + _int(6, 1)))

    tool = _str(1, "cmux-swift-scip") + _str(2, "1")
    metadata = _ld(1, _int(1, 0) + _ld(2, tool) + _str(3, "file://" + str(root.resolve()) + "/") + _int(4, 1))
    index = metadata + b"".join(docs)
    stats = {
        "units": len(units), "records": len(seen_records), "documents": len(files),
        "swift_documents": sum(1 for f in files if f.endswith(".swift")),
        "occurrences": n_occ, "definitions": n_def, "symbols_defined": len(defined_symbols),
        "read_seconds": round(read_s, 1), "convert_seconds": round(time.monotonic() - started, 1),
        "scip_bytes": len(index),
    }
    return index, stats


def _read_varint(buf: bytes, i: int) -> tuple[int, int]:
    shift = result = 0
    while True:
        b = buf[i]
        i += 1
        result |= (b & 0x7F) << shift
        if b < 0x80:
            return result, i
        shift += 7


def _read_fields(buf: bytes, start: int, end: int):
    i = start
    while i < end:
        key, i = _read_varint(buf, i)
        if key & 7 == 0:
            value, i = _read_varint(buf, i)
        elif key & 7 == 2:
            size, i = _read_varint(buf, i)
            value, i = (i, i + size), i + size
        else:
            raise ValueError(f"wire type {key & 7} at {i}")
        yield key >> 3, value


def _ints(buf: bytes, span) -> list[int]:
    out, i = [], span[0]
    while i < span[1]:
        v, i = _read_varint(buf, i)
        out.append(v)
    return out


def check(path: Path) -> dict:
    """Read an index back: documents, definitions, references, and the caller of each reference found through the
    definitions' enclosing ranges (what a SCIP reader does). Raises when the index is empty or unparseable."""
    buf = gzip.decompress(path.read_bytes())
    docs = defs = refs = with_caller = infos = impls = 0
    sample = []
    for n, span in _read_fields(buf, 0, len(buf)):
        if n != 2:
            continue
        docs += 1
        rel, occ, encl = "", [], []
        for dn, dv in _read_fields(buf, *span):
            if dn == 1:
                rel = buf[dv[0]:dv[1]].decode()
            elif dn == 2:
                rng, sym, roles, er = [], "", 0, None
                for on, ov in _read_fields(buf, *dv):
                    if on == 1:
                        rng = _ints(buf, ov)
                    elif on == 2:
                        sym = buf[ov[0]:ov[1]].decode()
                    elif on == 3:
                        roles = ov
                    elif on == 7:
                        er = _ints(buf, ov)
                occ.append((rng, sym, roles))
                if er:
                    encl.append((er, sym))
            elif dn == 3:
                infos += 1
                for sn, sv in _read_fields(buf, *dv):
                    if sn == 4:
                        impls += 1
        for rng, sym, roles in occ:
            if roles & 1:
                defs += 1
                continue
            refs += 1
            at = (rng[0], rng[1])
            inside = [(e, s) for e, s in encl if (e[0], e[1]) <= at <= (e[2], e[3])]
            if inside:
                with_caller += 1
                caller = max(inside, key=lambda x: (x[0][0], x[0][1]))[1]
                if len(sample) < 5:
                    sample.append(f"{rel}:{rng[0] + 1} {caller} -> {sym}")
    if not docs or not defs:
        raise SystemExit(f"swift_scip check: {path}: {docs} documents, {defs} definitions")
    return {"documents": docs, "definitions": defs, "references": refs, "references_with_caller": with_caller,
            "symbol_infos": infos, "implementation_relationships": impls, "sample_calls": sample}


def main(argv=None) -> int:
    argv = sys.argv[1:] if argv is None else argv
    if argv[:1] == ["check"]:
        print("swift_scip check: " + json.dumps(check(Path(argv[1])), indent=1))
        return 0
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("store", type=Path)
    ap.add_argument("root", type=Path)
    ap.add_argument("out", type=Path)
    ap.add_argument("--meta", type=Path)
    ap.add_argument("--lib")
    args = ap.parse_args(argv)
    # A bound, so a wedged read never holds the build that called it (CMUX_CODE_INDEX_SWIFT_BUDGET_S, default 15 min).
    signal.alarm(int(os.environ.get("CMUX_CODE_INDEX_SWIFT_BUDGET_S", "900")))
    store = IndexStore(args.lib or find_lib(), args.store)
    index, stats = convert(store, args.root)
    args.out.parent.mkdir(parents=True, exist_ok=True)
    with gzip.open(args.out, "wb", compresslevel=6) as f:
        f.write(index)
    stats["scip_gz_bytes"] = args.out.stat().st_size
    try:
        tracked = subprocess.run(["git", "-C", str(args.root), "ls-files", "*.swift"], capture_output=True,
                                 text=True, timeout=120).stdout.split()
        stats["swift_files_tracked"] = len(tracked)
    except (OSError, subprocess.SubprocessError):
        pass
    print("swift_scip: " + json.dumps(stats, sort_keys=True))
    if args.meta:
        args.meta.write_text(json.dumps(stats, indent=1, sort_keys=True) + "\n")
    return 0 if stats["documents"] else 1


if __name__ == "__main__":
    sys.exit(main())
