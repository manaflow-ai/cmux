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
import re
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
    env_lib = os.environ.get("CMUX_INDEXSTORE_LIB", "")
    if env_lib and os.path.exists(env_lib):
        return env_lib
    try:
        dev = subprocess.run(["xcode-select", "-p"], capture_output=True, text=True, timeout=30).stdout.strip()
        if dev:
            cand = f"{dev}/Toolchains/XcodeDefault.xctoolchain/usr/lib/libIndexStore.dylib"
            if os.path.exists(cand):
                return cand
    except (OSError, subprocess.SubprocessError):
        pass
    try:
        swift = subprocess.run(["xcrun", "--find", "swift"], capture_output=True, text=True, timeout=30).stdout.strip()
        if swift:
            cand = str(Path(swift).resolve().parent.parent / "lib" / "libIndexStore.dylib")
            if os.path.exists(cand):
                return cand
    except (OSError, subprocess.SubprocessError):
        pass
    if os.path.exists("/usr/lib/libIndexStore.so"):
        return "/usr/lib/libIndexStore.so"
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
        vdirs = []
        try:
            with os.scandir(self.path) as it:
                for entry in it:
                    if entry.name.startswith("v") and entry.is_dir():
                        vdirs.append(entry.name)
        except OSError:
            return names
        vdirs.sort()
        for vd in vdirs:
            units_dir = os.path.join(self.path, vd, "units")
            try:
                with os.scandir(units_dir) as uit:
                    u_names = [e.name for e in uit if not e.name.startswith(".")]
            except OSError:
                continue
            u_names.sort()
            names.extend(u_names)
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
        line_ref, col_ref = ctypes.byref(line), ctypes.byref(col)
        get_usr = L.indexstore_symbol_get_usr
        get_name = L.indexstore_symbol_get_name
        get_kind = L.indexstore_symbol_get_kind
        get_lang = L.indexstore_symbol_get_language
        occ_roles = L.indexstore_occurrence_get_roles
        occ_sym = L.indexstore_occurrence_get_symbol
        occ_lc = L.indexstore_occurrence_get_line_col
        occ_rels_apply = L.indexstore_occurrence_relations_apply_f
        rel_roles = L.indexstore_symbol_relation_get_roles
        rel_sym = L.indexstore_symbol_relation_get_symbol

        def usr(sym) -> str:
            u = usr_of.get(sym)
            if u is None:
                u = usr_of[sym] = get_usr(sym).text()
                if u and u not in symbols:
                    symbols[u] = (get_name(sym).text(), get_kind(sym), get_lang(sym))
            return u

        cur_rels: list = []

        def rel(_c, r):
            cur_rels.append((rel_roles(r), usr(rel_sym(r))))
            return True

        # Hoist libffi trampoline creation once per record instead of once per occurrence.
        rel_cb = APPLIER(rel)

        def each(_ctx, occ):
            nonlocal cur_rels
            roles = occ_roles(occ)
            if roles & IMPLICIT:
                return True
            u = usr(occ_sym(occ))
            if not u:
                return True
            occ_lc(occ, line_ref, col_ref)
            if roles & ~0xFF:  # any relation bit
                cur_rels = []
                occ_rels_apply(occ, None, rel_cb)
                rels = cur_rels
            else:
                rels = []
            out.append((line.value, col.value, u, roles, rels))
            return True

        try:
            L.indexstore_record_reader_occurrences_apply_f(reader, None, APPLIER(each))
        finally:
            L.indexstore_record_reader_dispose(reader)
        return out


# --- SCIP (scip.proto) writer -------------------------------------------------------------------------------------

def _encode_varint_slow(n: int) -> bytes:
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


_VARINT_CACHE: tuple[bytes, ...] = tuple(_encode_varint_slow(i) for i in range(16384))
_TAG_LD: tuple[bytes, ...] = tuple(_VARINT_CACHE[f << 3 | 2] for f in range(16))
_TAG_INT: tuple[bytes, ...] = tuple(_VARINT_CACHE[f << 3] for f in range(16))
_ROLE_BYTES: tuple[bytes, ...] = tuple(b"" if r == 0 else _TAG_INT[3] + _VARINT_CACHE[r] for r in range(16))
_SIMPLE_IDENT_RE = re.compile(r"^[A-Za-z0-9_+$-]+\Z")


def _varint(n: int) -> bytes:
    if 0 <= n < 16384:
        return _VARINT_CACHE[n]
    return _encode_varint_slow(n)


def _ld(field: int, payload: bytes) -> bytes:
    tag = _TAG_LD[field] if field < 16 else _varint(field << 3 | 2)
    plen = len(payload)
    lbytes = _VARINT_CACHE[plen] if plen < 16384 else _encode_varint_slow(plen)
    return tag + lbytes + payload


def _str(field: int, s: str) -> bytes:
    return _ld(field, s.encode("utf-8")) if s else b""


def _int(field: int, n: int) -> bytes:
    if not n:
        return b""
    tag = _TAG_INT[field] if field < 16 else _varint(field << 3)
    vbytes = _VARINT_CACHE[n] if 0 <= n < 16384 else _encode_varint_slow(n)
    return tag + vbytes


def _packed(field: int, values) -> bytes:
    vc = _VARINT_CACHE
    return _ld(field, b"".join(vc[v] if 0 <= v < 16384 else _encode_varint_slow(v) for v in values))


def _ident(name: str) -> str:
    if name and _SIMPLE_IDENT_RE.match(name) is not None:
        return name
    return "`" + name.replace("`", "``") + "`"


def base_name(name: str) -> str:
    return name.split("(", 1)[0] or name


def labels(name: str) -> str:
    inner = name[name.find("(") + 1:name.rfind(")")] if "(" in name else ""
    return "_".join(p if p else "_" for p in inner.split(":")[:-1]) or "_"


def convert(store: IndexStore, root: Path, log=print) -> tuple[bytes, dict]:
    started = time.monotonic()
    root_resolved = str(root.resolve())
    root_s = root_resolved + "/"
    root_s_len = len(root_s)
    symbols: dict[str, tuple[str, int, int]] = {}
    files: dict[str, dict] = {}   # relpath -> {"module": str, "occ": dict}
    seen_records = set()
    realpath_cache: dict[str, str] = {}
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
            real = realpath_cache.get(path)
            if real is None:
                real = realpath_cache[path] = os.path.realpath(path)
            if not real.startswith(root_s) or any(d in real for d in SKIP_DIRS):
                continue
            seen_records.add(record)
            occ = store.occurrences(record, symbols)
            if occ is None:
                continue
            rel = real[root_s_len:]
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
    sym_field_cache: dict[str, bytes] = {}
    width_cache: dict[str, int] = {}
    vc = _VARINT_CACHE
    role_bytes = _ROLE_BYTES
    def_decl_mask = DEFINITION | DECLARATION
    tag_occ = _TAG_LD[2]
    tag_rng = _TAG_LD[1]
    tag_encl = _TAG_LD[7]
    for rel in sorted(files):
        entry = files[rel]
        occs, infos = [], {}
        for (line, col, usr, roles), _o in sorted(entry["occ"].items()):
            name, kind, lang = symbols.get(usr, ("", 0, 0))
            if usr not in defined_in and lang == LANG_SWIFT:
                continue  # an SDK or package symbol: no definition in this checkout
            if kind == 9:
                continue  # `extension T`: the reference to T it carries is the occurrence
            sym = names.get(usr)
            if sym is None:
                sym = descriptor(usr)
            sym_b = sym_field_cache.get(sym)
            if sym_b is None:
                sym_b = sym_field_cache[sym] = _str(2, sym)
            is_def = bool(roles & def_decl_mask)
            scip_roles = (1 if is_def else 0) | (4 if roles & WRITE else 0) | (8 if roles & READ else 0)
            l0 = line - 1 if line > 0 else 0
            c0 = col - 1 if col > 0 else 0
            width = width_cache.get(name)
            if width is None:
                width = width_cache[name] = len(base_name(name).encode()) or 1
            c1 = c0 + width
            r_pay = (
                (vc[l0] if l0 < 16384 else _encode_varint_slow(l0))
                + (vc[c0] if c0 < 16384 else _encode_varint_slow(c0))
                + (vc[c1] if c1 < 16384 else _encode_varint_slow(c1))
            )
            body = tag_rng + vc[len(r_pay)] + r_pay + sym_b + role_bytes[scip_roles]
            if is_def:
                c_end = contained.get((rel, usr))
                if c_end is not None:
                    el, ec = c_end
                    el0 = el - 1
                    ec0 = ec - 1
                    if (el0, ec0) > (l0, c0):
                        ec0_clamp = ec0 if ec0 > 0 else 0
                        e_pay = (
                            (vc[l0] if l0 < 16384 else _encode_varint_slow(l0))
                            + (vc[c0] if c0 < 16384 else _encode_varint_slow(c0))
                            + (vc[el0] if 0 <= el0 < 16384 else _encode_varint_slow(el0))
                            + (vc[ec0_clamp] if ec0_clamp < 16384 else _encode_varint_slow(ec0_clamp))
                        )
                        body += tag_encl + vc[len(e_pay)] + e_pay
            blen = len(body)
            occs.append(tag_occ + (vc[blen] if blen < 16384 else _encode_varint_slow(blen)) + body)
            n_occ += 1
            if is_def and usr in defined_in and sym not in infos:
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
    metadata = _ld(1, _int(1, 0) + _ld(2, tool) + _str(3, "file://" + root_resolved + "/") + _int(4, 1))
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
    b = buf[i]
    if b < 0x80:
        return b, i + 1
    result = b & 0x7F
    i += 1
    shift = 7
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
        b = buf[i]
        if b < 0x80:
            key = b
            i += 1
        else:
            key, i = _read_varint(buf, i)
        wt = key & 7
        if wt == 0:
            b = buf[i]
            if b < 0x80:
                value = b
                i += 1
            else:
                value, i = _read_varint(buf, i)
        elif wt == 2:
            b = buf[i]
            if b < 0x80:
                size = b
                i += 1
            else:
                size, i = _read_varint(buf, i)
            value, i = (i, i + size), i + size
        else:
            raise ValueError(f"wire type {wt} at {i}")
        yield key >> 3, value


def _ints(buf: bytes, span) -> list[int]:
    out: list[int] = []
    i, end = span
    while i < end:
        b = buf[i]
        if b < 0x80:
            out.append(b)
            i += 1
        else:
            v, i = _read_varint(buf, i)
            out.append(v)
    return out


def check(path: Path) -> dict:
    """Read an index back: documents, definitions, references, and the caller of each reference found through the
    definitions' enclosing ranges (what a SCIP reader does). Raises when the index is empty or unparseable."""
    buf = gzip.decompress(path.read_bytes())
    docs = defs = refs = with_caller = infos = impls = 0
    sample: list[str] = []
    for n, span in _read_fields(buf, 0, len(buf)):
        if n != 2:
            continue
        docs += 1
        rel_span: tuple[int, int] | None = None
        doc_refs: list[tuple[int, int, tuple[int, int] | None]] = []
        encl: list[tuple[int, int, int, int, int, tuple[int, int] | None]] = []
        refs_sorted = True
        prev_l = -1
        prev_c = -1
        for dn, dv in _read_fields(buf, *span):
            if dn == 1:
                rel_span = dv
            elif dn == 2:
                r0 = r1 = 0
                sym_span: tuple[int, int] | None = None
                roles = 0
                er_span: tuple[int, int] | None = None
                for on, ov in _read_fields(buf, *dv):
                    if on == 1:
                        # Only line and start col are needed from occurrence range.
                        i, end_o = ov
                        b = buf[i]
                        if b < 0x80:
                            r0, i = b, i + 1
                        else:
                            r0, i = _read_varint(buf, i)
                        if i < end_o:
                            b = buf[i]
                            if b < 0x80:
                                r1 = b
                            else:
                                r1, _ = _read_varint(buf, i)
                    elif on == 2:
                        sym_span = ov
                    elif on == 3:
                        roles = ov
                    elif on == 7:
                        er_span = ov
                if er_span is not None:
                    er = _ints(buf, er_span)
                    if er:
                        encl.append((er[0], er[1], er[2], er[3], len(encl), sym_span))
                if roles & 1:
                    defs += 1
                else:
                    refs += 1
                    if refs_sorted and (r0 < prev_l or (r0 == prev_l and r1 < prev_c)):
                        refs_sorted = False
                    prev_l, prev_c = r0, r1
                    doc_refs.append((r0, r1, sym_span))
            elif dn == 3:
                infos += 1
                for sn, _sv in _read_fields(buf, *dv):
                    if sn == 4:
                        impls += 1
        if not encl or not doc_refs:
            continue
        # Sweep-line caller lookup: O((refs + encl) log encl) instead of O(refs * encl).
        encl.sort(key=lambda x: (x[0], x[1], x[4]))
        n_encl = len(encl)
        need_sample = len(sample) < 5
        rel = buf[rel_span[0]:rel_span[1]].decode() if (need_sample and rel_span is not None) else ""
        if refs_sorted:
            ei = 0
            active: list[tuple[int, int, int, int, int, tuple[int, int] | None]] = []
            for r0, r1, sym_span in doc_refs:
                while ei < n_encl:
                    e = encl[ei]
                    if e[0] > r0 or (e[0] == r0 and e[1] > r1):
                        break
                    if e[2] > r0 or (e[2] == r0 and e[3] >= r1):
                        active.append(e)
                    ei += 1
                if active:
                    if len(active) == 1:
                        e0 = active[0]
                        if e0[2] < r0 or (e0[2] == r0 and e0[3] < r1):
                            active.clear()
                    else:
                        active = [e for e in active if e[2] > r0 or (e[2] == r0 and e[3] >= r1)]
                if active:
                    with_caller += 1
                    if need_sample:
                        best = active[0]
                        if len(active) > 1:
                            for e in active[1:]:
                                if e[0] > best[0] or (e[0] == best[0] and (e[1] > best[1] or (e[1] == best[1] and e[4] < best[4]))):
                                    best = e
                        c_span = best[5]
                        caller = buf[c_span[0]:c_span[1]].decode() if c_span is not None else ""
                        sym = buf[sym_span[0]:sym_span[1]].decode() if sym_span is not None else ""
                        sample.append(f"{rel}:{r0 + 1} {caller} -> {sym}")
                        if len(sample) >= 5:
                            need_sample = False
        else:
            indexed_refs = sorted(
                ((r0, r1, idx, sym_span) for idx, (r0, r1, sym_span) in enumerate(doc_refs)),
                key=lambda x: (x[0], x[1], x[2]),
            )
            ei = 0
            active = []
            pending_samples: list[tuple[int, str]] = []
            for r0, r1, orig_idx, sym_span in indexed_refs:
                while ei < n_encl:
                    e = encl[ei]
                    if e[0] > r0 or (e[0] == r0 and e[1] > r1):
                        break
                    if e[2] > r0 or (e[2] == r0 and e[3] >= r1):
                        active.append(e)
                    ei += 1
                if active:
                    active = [e for e in active if e[2] > r0 or (e[2] == r0 and e[3] >= r1)]
                if active:
                    with_caller += 1
                    if need_sample:
                        best = active[0]
                        if len(active) > 1:
                            for e in active[1:]:
                                if e[0] > best[0] or (e[0] == best[0] and (e[1] > best[1] or (e[1] == best[1] and e[4] < best[4]))):
                                    best = e
                        c_span = best[5]
                        caller = buf[c_span[0]:c_span[1]].decode() if c_span is not None else ""
                        sym = buf[sym_span[0]:sym_span[1]].decode() if sym_span is not None else ""
                        pending_samples.append((orig_idx, f"{rel}:{r0 + 1} {caller} -> {sym}"))
            if pending_samples:
                pending_samples.sort(key=lambda x: x[0])
                for _, entry in pending_samples[: 5 - len(sample)]:
                    sample.append(entry)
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
