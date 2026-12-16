"""Deterministic public Release replay. No Apple services, workflow writes or product builds."""
from copy import deepcopy
from graphlib import TopologicalSorter
import hashlib
from itertools import product
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(ROOT / "scripts/ci"), str(ROOT / "tests")]
import public_release_graph as release
from test_universal_reuse_plan import evidence, make_fake_lipo, write_fake_macho

ARM, INTEL = release.THIN
ALL = release.ALL
CLOSURE = dict(source_root="Packages/macOS", sdk="macosx15", deployment="13.0",
               dependencies={"ffi": "1" * 64, "helper": "2" * 64, "resolver": "3" * 64})


def completed(nodes, failed=()):
    done = set()
    for name in TopologicalSorter(nodes).static_order():
        if name not in failed and done.issuperset(nodes.get(name, ())):
            done.add(name)
    return done


class Matrix(unittest.TestCase):
    def test_release_variants_and_names(self):
        for mode, builds, shipped in (("arm64", (ARM,), (ARM,)), ("x86_64", (INTEL,), (INTEL,)),
                                      ("split", (ARM, INTEL), (ARM, INTEL)),
                                      ("universal", ("universal",), ("universal",)),
                                      ("all", (ARM, INTEL), ALL)):
            nodes = release.graph(mode)
            self.assertEqual({n for n in nodes if n.startswith("compile/")}, {f"compile/{v}" for v in builds})
            for step in ("sign", "notarize", "verify", "retain"):
                self.assertEqual({n for n in nodes if n.startswith(step+"/")}, {f"{step}/{v}" for v in shipped})
            for v in shipped:
                self.assertIn(f"unsigned/{v}", nodes[f"bundle/{v}"])
                self.assertEqual(nodes[f"sign/{v}"], (f"bundle/{v}",))
                self.assertEqual(nodes[f"notarize/{v}"], (f"sign/{v}",))
                self.assertEqual(nodes[f"verify/{v}"], (f"notarize/{v}",))
            self.assertEqual(nodes["publish"], tuple(f"retain/{v}" for v in shipped))
            self.assertIn("publish", completed(nodes))
        paths = [release.paths(v) for v in ALL]
        self.assertEqual(len({name for row in paths for name in row}), 15)
        self.assertEqual([p[3] for p in paths], ["cmux-macos-arm64.dmg", "cmux-macos-x86_64.dmg", "cmux-macos.dmg"])
        with self.assertRaises(KeyError):
            release.graph("unknown")

    def test_independent_hits_misses_and_mismatches(self):
        for statuses in product(("hit", "missing", "mismatch"), repeat=2):
            doc = evidence()
            hits = set()
            for arch, status in zip(release.THIN, statuses):
                if status == "missing":
                    doc.pop(arch)
                if status == "mismatch":
                    doc[arch]["toolchain_sha256"] = "0" * 64
                try:
                    release.replay.inventory(doc.get(arch), arch, doc["target"])
                    hits.add(arch)
                except release.replay.Mismatch:
                    pass
            nodes = release.graph("all", hits=hits)
            for arch, status in zip(release.THIN, statuses):
                self.assertEqual(f"compile/{arch}" in nodes, status != "hit")
            self.assertEqual(nodes["assemble/universal"], ("unsigned/arm64", "unsigned/x86_64"))
            self.assertNotIn("compile/universal", nodes)

    def test_failures_are_local_and_publish_only_retries_keep_tested_bytes(self):
        nodes = release.graph("all")
        for arch, other in ((ARM, INTEL), (INTEL, ARM)):
            done = completed(nodes, [f"compile/{other}"])
            self.assertIn(f"retain/{arch}", done)
            self.assertNotIn("sign/universal", done)
            self.assertNotIn("publish", done)
            retry = release.graph("all", hits=[arch], tested=[arch])
            self.assertNotIn(f"sign/{arch}", retry)
            self.assertIn(f"compile/{other}", retry)
            self.assertIn("assemble/universal", retry)
            self.assertIn("compile/universal", release.graph("all", tested=[arch]))
        for failure in ("helper", "resolve", "assemble/universal", "sign/universal", "notarize/arm64"):
            self.assertNotIn("publish", completed(nodes, [failure]))
        self.assertIn("publish", completed(release.graph("all", deltas=[ARM]), ["delta/arm64"]))
        self.assertIn("publish", completed(nodes))  # no previous delta base
        self.assertIn("retain/universal", completed(nodes, ["publish"]))
        self.assertEqual(set(release.graph("all", tested=ALL)), {"publish", *nodes["publish"]})


class Assembly(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.attempt = self.root / "attempt"
        self.attempt.mkdir()
        self.lipo = str(make_fake_lipo(self.root))
        self.dwarfdump = self.root / "fixture-dwarfdump"
        self.dwarfdump.write_text("#!/bin/sh\necho 'UUID: " + "a"*36 + " (arm64)'\necho 'UUID: " + "b"*36 + " (x86_64)'\n")
        self.dwarfdump.chmod(0o755)
        self.archives = {}
        self.doc = evidence()
        self.info = dict(zip(release.VERSION, ("org.example.fixture", "1.2.3", "17")))
        self.doc["target"].update(self.info)
        for arch in release.THIN:
            self.doc["target"]["inputs_sha256"] = self.doc[arch]["inputs_sha256"] = release.input_key(**CLOSURE)
            build = self.root / release.paths(arch)[0]
            app = build / "cmux.app"
            write_fake_macho(app / release.MAIN, arch)
            write_fake_macho(build / release.DWARF, arch)
            (app / "Contents/Info.plist").write_bytes(plistlib.dumps(self.info))
            cef = app / release.replay.CEF / "Versions/A/Resources"
            cef.mkdir(parents=True)
            (cef / f"v8_context_snapshot.{arch}.bin").write_bytes(arch.encode())
            if arch == ARM:
                (app / release.replay.RBH).mkdir(parents=True)
                (app / release.replay.RBH / "fixture").write_bytes(b"browser")
            self.record(arch)
        (self.root / "shared-cache").write_bytes(b"keep")

    def record(self, arch):
        build = self.root / release.paths(arch)[0]
        app = build / "cmux.app"
        archive = self.root / release.paths(arch)[1]
        with tarfile.open(archive, "w:gz") as tar:
            for name in release.products.product_members(build):
                tar.add(build / name, arcname=name)
        self.archives[arch] = archive
        sha = release.digest(archive)
        self.doc["target"]["producers"][arch]["archive_sha256"] = sha
        self.doc[arch]["producer"]["archive_sha256"] = sha
        files = self.doc[arch]["files"] = {}
        for p in app.rglob("*"):
            if p.is_file():
                item = dict(kind="resource", sha256=release.digest(p), bytes=p.stat().st_size)
                if release.merge.is_macho_magic(p):
                    item.update(kind="macho", archs=[arch], abi_sha256="a" * 64)
                files[p.relative_to(app).as_posix()] = item

    def snapshot(self):
        return {p: release.digest(p) for p in self.root.rglob("*") if p.is_file() and self.attempt not in p.parents}

    def assemble(self):
        before = self.snapshot()
        try:
            return release.assemble(self.doc, self.archives, self.attempt, lipo=self.lipo,
                                    dwarfdump=self.dwarfdump)
        finally:
            self.assertEqual(before, self.snapshot())

    def test_verified_private_assembly_and_no_clobber(self):
        result = self.assemble()
        self.assertEqual(result["decision"], "assembled-offline", result)
        self.assertEqual((result["merged_macho"], result["merged_dsyms"]), (1, 1))
        out = self.attempt / "unsigned-universal.tar.gz"
        with self.assertRaises(FileExistsError):
            self.assemble()
        self.assertEqual(release.digest(out), result["sha256"])
        self.assertEqual(list(self.attempt.iterdir()), [out])

    @unittest.skipUnless(all(shutil.which(tool) for tool in
                             ("llvm-mc", "ld64.lld", "llvm-lipo", "dsymutil", "llvm-dwarfdump", "llvm-nm")),
                         "optional LLVM Mach-O tools unavailable")
    def test_real_macho_slices_and_dwarf_uuids(self):
        self.lipo = "llvm-lipo"
        self.dwarfdump = "llvm-dwarfdump"

        def uuids(binary):
            lines = subprocess.check_output(["llvm-dwarfdump", "--uuid", binary], text=True).splitlines()
            return {(row.split()[1], row.split()[2]) for row in lines}

        expected = set()
        for arch in release.THIN:
            base = self.root / release.paths(arch)[0]
            binary = base / "cmux.app" / release.MAIN
            obj = base / "fixture.o"
            subprocess.run(["llvm-mc", "-triple=" + arch + "-apple-macosx13.0", "-filetype=obj", "-g",
                            "-o", obj], input=b".text\n.globl _main\n_main:\nret\n", check=True)
            subprocess.run(["ld64.lld", "-arch", arch, "-platform_version", "macos", "13.0", "15.0",
                            "-no_adhoc_codesign", "-o", binary, obj], check=True)
            subprocess.run(["dsymutil", "--flat", "-o", base / release.DWARF, binary], check=True)
            self.assertEqual(uuids(binary), uuids(base / release.DWARF))
            expected.update(uuids(binary))
            self.record(arch)
            exports = subprocess.check_output(["llvm-nm", "-gjU", binary])
            self.doc[arch]["files"][release.MAIN]["abi_sha256"] = hashlib.sha256(exports).hexdigest()
        self.assertEqual(len(expected), 2)
        result = self.assemble()
        self.assertEqual(result["decision"], "assembled-offline", result)
        out = self.root / "unpacked"
        release.products.unpack(self.attempt / "unsigned-universal.tar.gz", out)
        self.assertEqual(uuids(out / "cmux.app" / release.MAIN), expected)
        self.assertEqual(uuids(out / release.DWARF), expected)

    def test_contract_invalidation_and_wrong_bytes(self):
        original = deepcopy(self.doc)
        for key, value in (("source_root", "other"), ("sdk", "macosx14"), ("deployment", "14.0"),
                           ("dependencies", {"ffi": "1" * 64})):
            self.doc = deepcopy(original)
            self.doc[INTEL]["inputs_sha256"] = release.input_key(**{**CLOSURE, key: value})
            self.assertEqual(self.assemble()["decision"], "fallback-full-universal")
        for field in release.VERSION:
            self.doc = deepcopy(original)
            self.doc["target"][field] = "wrong"
            self.assertIn(field, self.assemble()["reason"])
        for arch in release.THIN:
            self.doc = deepcopy(original)
            self.doc["target"]["producers"][arch]["archive_sha256"] = self.doc[arch]["producer"]["archive_sha256"] = "a"*64
            self.assertIn("digest", self.assemble()["reason"])
        self.doc = original
        self.doc[ARM]["files"][release.MAIN]["sha256"] = "0"*64
        self.assertIn(release.MAIN, self.assemble()["reason"])
        self.assertFalse(list(self.attempt.iterdir()))

    def test_unsafe_attempt_or_unsigned_product_cannot_cross_into_a_sibling(self):
        alias = self.root / "redirect"
        alias.symlink_to(self.root / release.paths(ARM)[0])
        with self.assertRaises(ValueError):
            release.assemble(self.doc, self.archives, alias, lipo=self.lipo)
        self.assertFalse((alias / "unsigned-universal.tar.gz").exists())
        for arch in release.THIN:
            path = self.root / release.paths(arch)[0] / "cmux.app/Contents/Resources/link"
            path.parent.mkdir(parents=True)
            path.symlink_to("../Info.plist")
            self.record(arch)
        self.assertIn("link", self.assemble()["reason"])
        self.assertFalse(list(self.attempt.iterdir()))

    def test_wrong_actual_architecture_and_missing_symbols(self):
        build = self.root / release.paths(INTEL)[0]
        write_fake_macho(build / "cmux.app" / release.MAIN, ARM)
        self.record(INTEL)
        self.assertIn("archs", self.assemble()["reason"])
        write_fake_macho(build / "cmux.app" / release.MAIN, INTEL)
        (build / release.DWARF).unlink()
        self.record(INTEL)
        self.assertIn("dSYM", self.assemble()["reason"])

    def test_wrong_dwarf_uuid_cannot_promote(self):
        ids = {("first", ARM), ("second", INTEL)}
        with patch.object(release, "uuids", side_effect=[ids, {("first", ARM), ("wrong", INTEL)}]):
            self.assertIn("UUID", self.assemble()["reason"])
        self.assertFalse(list(self.attempt.iterdir()))

    def test_interrupted_or_failed_merge_leaves_no_partial_product(self):
        for failure in (KeyboardInterrupt(), release.merge.MergeError("lipo failed")):
            with patch.object(release.merge, "merge_products", side_effect=failure):
                if isinstance(failure, KeyboardInterrupt):
                    with self.assertRaises(KeyboardInterrupt):
                        self.assemble()
                else:
                    self.assertEqual(self.assemble()["decision"], "fallback-full-universal")
                    retry = release.graph("all", tested=release.THIN, fallback=True)
                    self.assertEqual([n for n in retry if n.startswith("compile/")], ["compile/universal"])
            self.assertFalse(list(self.attempt.iterdir()))


if __name__ == "__main__":
    unittest.main()
