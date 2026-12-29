#!/usr/bin/env python3
"""The cmux NEXT Nightly app's whole-product reuse (scripts/ci/nightly_release_product_reuse.py).

The key and the record namespace are tests/test_nightly_release_product_key.py.

- The products round-trip with their symlinks; an archive that could write outside the products
  directory, or an app without its optional engine, is refused.
- nightly.yml passes every decide output its skipped steps read into the key.
- A record is written only by a fresh VM whose DerivedData and compilation cache start empty, and
  never while vars.CI_NIGHTLY_NEXT_PRODUCT_REUSE is 0 (Recording).
"""

from __future__ import annotations

import functools
import io
import json
import os
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest

import yaml
import unittest.mock
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci"))
sys.path.insert(0, str(ROOT / "tests"))
from nightly_workflow_text import write_out_step_aliases  # noqa: E402
import dev_release_product_reuse as reuse  # noqa: E402
import job_input_fingerprint as fingerprint  # noqa: E402
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)
from test_dev_release_product_key import git  # noqa: E402
import nightly_release_product_reuse as nightly  # noqa: E402
from nightly_workflow_text import nightly_source  # noqa: E402  (nightly.yml with build-nightly-app put back)


def make_app(products: Path, engine: bool = True) -> None:
    app = products / "cmux.app/Contents"
    (app / "MacOS").mkdir(parents=True)
    (app / "Info.plist").write_text("<plist/>")
    (app / "MacOS/cmux").write_bytes(b"\xcf\xfa\xed\xfe binary")
    (app / "MacOS/cmux").chmod(0o755)
    if engine:
        framework = app / "Frameworks/Chromium Embedded Framework.framework"
        (framework / "Versions/A").mkdir(parents=True)
        (framework / "Versions/A/Chromium Embedded Framework").write_bytes(b"engine")
        (framework / "Versions/Current").symlink_to("A")
        (framework / "Chromium Embedded Framework").symlink_to("Versions/Current/Chromium Embedded Framework")
        (app / "Helpers/cmux-remote-browser-host.app/Contents").mkdir(parents=True)
    dsym = products / "cmux.app.dSYM/Contents/Resources/DWARF"
    dsym.mkdir(parents=True)
    (dsym / "cmux").write_bytes(b"dwarf")
    (products / "PackageFrameworks/Foo.framework.dSYM").mkdir(parents=True)
    (products / "Other.swiftmodule").mkdir()


class Products(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)

    def tearDown(self):
        self.tmp.cleanup()

    def test_member_walk_prunes_already_selected_trees(self):
        products = self.dir / "built"
        make_app(products)
        (products / "cmux.app/Contents/ignored.dSYM").mkdir()
        (products / "cmux.app.dSYM/nested.dSYM").mkdir()
        (products / "PackageFrameworks/Foo.framework.dSYM/nested.dSYM").mkdir()
        (products / "PackageFrameworks/linked.dSYM").symlink_to("Foo.framework.dSYM", target_is_directory=True)
        (products / "standalone.dSYM").touch()
        (products / "alias").symlink_to("PackageFrameworks", target_is_directory=True)
        expected = [nightly.APP]
        for path in sorted(products.rglob("*.dSYM")):
            rel = path.relative_to(products)
            if rel.parts[0] != nightly.APP and not any(part.endswith(".dSYM") for part in rel.parts[:-1]):
                expected.append(str(rel))
        scanned = []
        real_scandir = os.scandir

        def trace_scandir(path):
            scanned.append(Path(path).relative_to(products))
            return real_scandir(path)

        with unittest.mock.patch.object(nightly.os, "scandir", side_effect=trace_scandir):
            self.assertEqual(nightly.product_members(products), expected)
        self.assertIn(Path("PackageFrameworks"), scanned)
        self.assertFalse(any(p.parts and (p.parts[0] == nightly.APP
                         or any(part.endswith(".dSYM") for part in p.parts)
                         or p.parts[0] == "alias") for p in scanned), scanned)

    def test_the_app_and_its_dsyms_round_trip(self):
        make_app(self.dir / "built")
        out = nightly.pack(self.dir / "built", self.dir / "p.tar.gz")
        self.assertTrue(out["archive"], out)
        with tarfile.open(out["archive"]) as archive:
            tops = {name.split("/")[0] for name in archive.getnames()}
        self.assertEqual(tops, {"cmux.app", "cmux.app.dSYM", "PackageFrameworks"})
        target = self.dir / "restored"
        nightly.unpack(Path(out["archive"]), target)
        framework = target / "cmux.app/Contents/Frameworks/Chromium Embedded Framework.framework"
        self.assertTrue((framework / "Versions/Current").is_symlink())
        self.assertEqual((framework / "Chromium Embedded Framework").read_bytes(), b"engine")
        self.assertTrue((target / "cmux.app/Contents/MacOS/cmux").stat().st_mode & 0o100)
        self.assertTrue((target / "cmux.app.dSYM/Contents/Resources/DWARF/cmux").is_file())
        self.assertFalse((target / "Other.swiftmodule").exists())

    def test_hard_linked_files_pack_as_plain_files(self):
        make_app(self.dir / "built")
        binary = self.dir / "built/cmux.app/Contents/MacOS/cmux"
        (binary.parent / "cmux-copy").hardlink_to(binary) if hasattr(Path, "hardlink_to") else \
            __import__("os").link(binary, binary.parent / "cmux-copy")
        out = nightly.pack(self.dir / "built", self.dir / "p.tar.gz")
        with tarfile.open(out["archive"]) as archive:
            self.assertFalse(any(member.islnk() for member in archive.getmembers()))
        nightly.unpack(Path(out["archive"]), self.dir / "restored")
        self.assertEqual((self.dir / "restored/cmux.app/Contents/MacOS/cmux-copy").read_bytes(), binary.read_bytes())

    def test_an_app_without_its_optional_engine_is_never_recorded(self):
        make_app(self.dir / "built", engine=False)
        out = nightly.pack(self.dir / "built", self.dir / "p.tar.gz")
        self.assertEqual(out["archive"], "")
        self.assertIn("Chromium Embedded Framework", out["reason"])

    def evil(self, member: tarfile.TarInfo, data: bytes = b"x") -> Path:
        path = self.dir / "evil.tar.gz"
        with tarfile.open(path, "w:gz") as archive:
            info = tarfile.TarInfo("cmux.app/Contents/Info.plist")
            info.size = 1
            archive.addfile(info, io.BytesIO(b"x"))
            if member.isfile():
                member.size = len(data)
                archive.addfile(member, io.BytesIO(data))
            else:
                archive.addfile(member)
        return path

    def test_an_archive_that_escapes_the_products_directory_is_refused(self):
        link = tarfile.TarInfo("cmux.app/Contents/escape")
        link.type, link.linkname = tarfile.SYMTYPE, "../../../outside"
        absolute = tarfile.TarInfo("cmux.app/Contents/abs")
        absolute.type, absolute.linkname = tarfile.SYMTYPE, "/etc/passwd"
        hard = tarfile.TarInfo("cmux.app/Contents/hard")
        hard.type, hard.linkname = tarfile.LNKTYPE, "cmux.app/Contents/Info.plist"
        for member in (tarfile.TarInfo("../outside"), tarfile.TarInfo("/tmp/outside"),
                       tarfile.TarInfo("stray.txt"), link, absolute, hard):
            with self.subTest(member=member.name):
                target = self.dir / "restored"
                with self.assertRaises(reuse.Miss):
                    nightly.unpack(self.evil(member), target)
                self.assertFalse(target.exists() and any(target.iterdir()))
                self.assertEqual([p.name for p in self.dir.iterdir() if p.name.startswith(".restored")], [])

    def tar_of(self, *members: tuple) -> Path:
        path = self.dir / "crafted.tar.gz"
        with tarfile.open(path, "w:gz", format=tarfile.PAX_FORMAT) as archive:
            info = tarfile.TarInfo("cmux.app/Contents/Info.plist")
            info.size = 1
            archive.addfile(info, io.BytesIO(b"x"))
            for name, link, pax in members:
                member = tarfile.TarInfo(name)
                if pax:
                    member.pax_headers = pax
                if link is None:
                    member.size = 1
                    archive.addfile(member, io.BytesIO(b"x"))
                else:
                    member.type, member.linkname = tarfile.SYMTYPE, link
                    archive.addfile(member)
        return path

    def test_a_symlink_chain_or_a_member_under_a_symlink_is_refused(self):
        cases = {
            "chain": [("cmux.app/Contents/a", ".", None), ("cmux.app/Contents/b", "a/../../..", None)],
            "through a link": [("cmux.app/Contents/a", ".", None), ("cmux.app/Contents/a/payload", None, None)],
            "loop": [("cmux.app/Contents/a", "b", None), ("cmux.app/Contents/b", "a", None)],
            # On a case-insensitive volume A is a, so b leads three levels up and B/payload follows it;
            # the checks fold case, so a case-sensitive Linux runner refuses it too.
            "mixed case": [("cmux.app/Contents/a", ".", None), ("cmux.app/Contents/b", "A/../../..", None),
                           ("cmux.app/Contents/B/payload", None, None)],
            "duplicate": [("cmux.app/Contents/x", None, None), ("cmux.app/Contents/x", None, None)],
            "duplicate but for case": [("cmux.app/Contents/x", None, None), ("cmux.app/Contents/X", None, None)],
            # APFS also ignores Unicode normalization: é (one code point) and e + U+0301 are one name.
            "duplicate but for normalization": [("cmux.app/Contents/\u00e9", None, None),
                                                ("cmux.app/Contents/e\u0301", None, None)],
            "loops but for normalization": [("cmux.app/Contents/\u00e9", "e\u0301", None)],
            # Exactly named, a loops (a -> B/../a, and B is no link); folded, B is b and the walk
            # ends inside. Both walks run, so it is refused.
            "loops only by exact name": [("cmux.app/Contents/deep/deeper/f", None, None),
                                         ("cmux.app/Contents/a", "B/../a", None),
                                         ("cmux.app/Contents/b", "deep/deeper", None)],
            "huge pax header": [("cmux.app/Contents/y", None, {"comment": "z" * (nightly.MAX_EXTENSION_HEADER_BYTES + 1)})],
        }
        for index, (label, members) in enumerate(cases.items()):
            with self.subTest(case=label):
                target = self.dir / f"restored-{index}"
                with self.assertRaises(reuse.Miss):
                    nightly.unpack(self.tar_of(*members), target)
                self.assertFalse(target.exists() and any(target.iterdir()))
        # A link inside the app that stays inside it is kept.
        target = self.dir / "fine"
        nightly.unpack(self.tar_of(("cmux.app/Contents/Versions/A", None, None),
                                   ("cmux.app/Contents/Current", "Versions/A", None)), target)
        self.assertTrue((target / "cmux.app/Contents/Current").is_symlink())

    def test_a_symlinked_app_or_an_oversized_archive_is_refused(self):
        path = self.dir / "link.tar.gz"
        with tarfile.open(path, "w:gz") as archive:
            link = tarfile.TarInfo("cmux.app")
            link.type, link.linkname = tarfile.SYMTYPE, "cmux.app.dSYM"
            archive.addfile(link)
        with self.assertRaises(reuse.Miss):
            nightly.unpack(path, self.dir / "restored")
        make_app(self.dir / "built")
        out = nightly.pack(self.dir / "built", self.dir / "p.tar.gz")
        for bound, value in (("MAX_MEMBERS", 3), ("MAX_EXPANDED_BYTES", 4)):
            with self.subTest(bound=bound), unittest.mock.patch.object(nightly, bound, value):
                with self.assertRaises(reuse.Miss):
                    nightly.unpack(Path(out["archive"]), self.dir / "restored")
                self.assertFalse((self.dir / "restored").exists() and any((self.dir / "restored").iterdir()))

    def test_unpack_never_writes_over_a_build(self):
        make_app(self.dir / "built")
        out = nightly.pack(self.dir / "built", self.dir / "p.tar.gz")
        with self.assertRaises(reuse.Miss):
            nightly.unpack(Path(out["archive"]), self.dir / "built")

    def test_gz_unpack_decompresses_once_and_python_fallback_round_trips(self):
        make_app(self.dir / "built")
        # Both pigz (if installed) and Python gzip fallback round-trip identically and decompress once.
        with unittest.mock.patch.object(nightly, "_pigz_binary", return_value=None):
            fallback_out = nightly.pack(self.dir / "built", self.dir / "py.tar.gz")
            self.assertTrue(fallback_out["archive"], fallback_out)
            opens = []
            orig_open = nightly._open_tar_stream

            def counting_open(path):
                opens.append(path)
                return orig_open(path)

            with unittest.mock.patch.object(nightly, "_open_tar_stream", side_effect=counting_open):
                nightly.unpack(Path(fallback_out["archive"]), self.dir / "restored-py")
            # 1 decompression of py.tar.gz + 1 seekable raw_tar prescan (never 3x gzip decompression).
            self.assertEqual(len([p for p in opens if p.name == "py.tar.gz"]), 1, opens)
            self.assertEqual((self.dir / "restored-py/cmux.app/Contents/Info.plist").read_text(), "<plist/>")
            self.assertEqual([p.name for p in self.dir.iterdir() if p.name.endswith(".tar")], [])


class RunningWorkflow(unittest.TestCase):
    """The key reads nightly.yml from the build commit; the steps run from the workflow commit."""

    def test_a_build_of_an_older_commit_with_another_nightly_yml_never_reuses(self):
        import os
        import shutil
        import subprocess
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            git(repo, "init", "-q")
            (repo / "scripts/ci").mkdir(parents=True)
            shutil.copy(ROOT / "scripts/ci/nightly-release-product.sh", repo / "scripts/ci/")
            (repo / ".github/workflows").mkdir(parents=True)
            (repo / ".github/workflows/nightly.yml").write_text("old\n")
            git(repo, "add", "-A")
            git(repo, "commit", "-q", "-m", "build commit")
            build = git(repo, "rev-parse", "HEAD").strip()
            (repo / ".github/workflows/nightly.yml").write_text("new\n")
            git(repo, "commit", "-q", "-am", "workflow commit")
            workflow = git(repo, "rev-parse", "HEAD").strip()
            git(repo, "checkout", "-q", build)
            env = {k: v for k, v in os.environ.items() if k not in ("GITHUB_WORKFLOW_SHA", "GH_TOKEN", "GITHUB_TOKEN")}
            # Another blob, a commit nobody has, and no workflow commit at all: each is a miss.
            for sha in (workflow, "f" * 40, None):
                with self.subTest(workflow_sha=sha):
                    products = repo / "build-universal/Build/Products/Release"
                    (products / "cmux.app").mkdir(parents=True, exist_ok=True)
                    run_env = {**env, "RUNNER_TEMP": tmp, **({"GITHUB_WORKFLOW_SHA": sha} if sha else {})}
                    out = subprocess.run(["bash", str(repo / "scripts/ci/nightly-release-product.sh"), "lookup"],
                                         capture_output=True, text=True, env=run_env, cwd=repo, stdin=subprocess.DEVNULL)
                    self.assertEqual(out.returncode, 0, out.stderr)
                    self.assertIn("key=\n", out.stdout)
                    self.assertIn("hit=false", out.stdout)
                    # A miss never leaves a products directory for xcodebuild to merge into.
                    self.assertFalse(products.exists())


BLACKSMITH = "blacksmith-6vcpu-macos-26-7npprz7qqt554pxv"


class Recording(unittest.TestCase):
    """nightly-release-product.sh lookup prints record=true only with reuse on, a key, and a fresh VM
    whose build starts from empty DerivedData; record never packs for any other builder."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        tmp = Path(self.tmp.name)
        self.repo, self.temp, stubs = tmp / "repo", tmp / "runner-temp", tmp / "bin"
        shutil.copytree(ROOT / "scripts/ci", self.repo / "scripts/ci",
                        ignore=shutil.ignore_patterns("__pycache__", "tests"))
        (self.repo / "scripts/cmux-next").mkdir(parents=True)
        shutil.copy(ROOT / "scripts/cmux-next/web-bundle-key.py", self.repo / "scripts/cmux-next/")
        (self.repo / ".github/workflows").mkdir(parents=True)
        (self.repo / ".github/workflows/nightly.yml").write_text("name: nightly\n")
        git(self.repo, "init", "-q")
        git(self.repo, "add", "-A")
        git(self.repo, "commit", "-q", "-m", "c")
        stubs.mkdir()
        for name, text in (("xcodebuild", "Xcode 26.6\nBuild version 17F45"), ("xcrun", "26.5"), ("sw_vers", "26.0.1")):
            (stubs / name).write_text(f"#!/bin/sh\necho '{text}'\n")
            (stubs / name).chmod(0o755)
        self.env = {k: v for k, v in os.environ.items() if not k.startswith(("GITHUB_", "RUNNER_", "GH_"))}
        self.env.update(PATH=f"{stubs}:{os.environ['PATH']}", RUNNER_TEMP=str(self.temp), CMUX_TUI_TREE_KEY="own",
                        GITHUB_WORKFLOW_SHA=git(self.repo, "rev-parse", "HEAD").strip(),
                        **{f"NIGHTLY_PRODUCT_{name.upper()}": "" for name in fingerprint.NIGHTLY_PRODUCT_FLAGS})
        self.derived = self.repo / "build-universal"

    def tearDown(self):
        self.tmp.cleanup()

    def run_script(self, command: str, **env) -> dict:
        out = subprocess.run(["bash", str(self.repo / "scripts/ci/nightly-release-product.sh"), command],
                             capture_output=True, text=True, env={**self.env, **env}, cwd=self.repo, stdin=subprocess.DEVNULL)
        self.assertEqual(out.returncode, 0, out.stderr)
        return dict(line.split("=", 1) for line in out.stdout.splitlines() if "=" in line)

    def lookup(self, runner: str = BLACKSMITH, environment: str = "github-hosted", **env) -> dict:
        self.derived.mkdir(exist_ok=True)
        result = self.run_script("lookup", RUNNER_NAME=runner, RUNNER_ENVIRONMENT=environment, **env)
        self.assertRegex(result["key"], r"^[0-9a-f]{64}$")
        self.assertEqual(result["hit"], "false")
        return result

    def test_a_fresh_vm_that_starts_clean_records(self):
        self.assertEqual(self.lookup()["record"], "true")
        facts = json.loads((self.temp / "cmux-nightly-next-product/builder.json").read_text())
        self.assertEqual((facts["kind"], facts["runner_name"], facts["start"]), ("blacksmith", BLACKSMITH, reuse.CLEAN_START))
        self.assertEqual(self.lookup("GitHub Actions 1000276410")["record"], "true")

    def test_switched_off_reuse_never_records(self):
        self.assertEqual(self.lookup(SKIP_REASON="vars.CI_NIGHTLY_NEXT_PRODUCT_REUSE is 0")["record"], "false")

    def test_an_owned_runner_or_a_kept_tree_never_records(self):
        self.assertEqual(self.lookup("cmux74-glaeda-2", "self-hosted")["record"], "false")
        # An owned runner links its kept compilation cache into DerivedData before the lookup.
        self.derived.mkdir(exist_ok=True)
        (self.derived / "CompilationCache.noindex").symlink_to(self.repo)
        self.assertEqual(self.lookup()["record"], "false")
        (self.derived / "CompilationCache.noindex").unlink()
        (self.derived / "Build").mkdir()
        self.assertEqual(self.lookup()["record"], "false")

    def test_record_never_packs_for_a_builder_that_is_not_clean(self):
        self.lookup("cmux74-glaeda-2", "self-hosted")
        make_app(self.derived / "Build/Products/Release")
        result = self.run_script("record", KEY="d" * 64, BUILD_SHA="a" * 40)
        self.assertEqual((result["archive"], result["manifest"]), ("", ""))
        self.assertEqual(list((self.temp / "cmux-nightly-next-product").glob("*.tar.gz")), [])

    def test_builder_facts(self):
        derived = Path(self.tmp.name) / "dd"
        fresh = {"RUNNER_NAME": BLACKSMITH, "RUNNER_ENVIRONMENT": "github-hosted"}
        self.assertEqual(reuse.clean_builder(nightly.builder(fresh, derived)), "")  # absent counts as empty
        derived.mkdir()
        self.assertEqual(reuse.clean_builder(nightly.builder(fresh, derived)), "")
        (derived / "x").write_text("")
        self.assertIn("did not start clean", reuse.clean_builder(nightly.builder(fresh, derived)))
        link = Path(self.tmp.name) / "dd-link"
        link.symlink_to(self.repo)
        self.assertIn("did not start clean", reuse.clean_builder(nightly.builder(fresh, link)))
        owned = nightly.builder({"RUNNER_NAME": "cmux74-glaeda-2", "RUNNER_ENVIRONMENT": "self-hosted"}, derived)
        self.assertEqual((owned["kind"], owned["fresh_vm"]), ("owned", False))


_YAML_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


@functools.lru_cache(maxsize=4)
def _parse_yaml_text(text: str) -> dict:
    return yaml.load(text, Loader=_YAML_LOADER)


class Workflow(unittest.TestCase):
    def setUp(self):
        text = write_out_step_aliases(nightly_source())
        self.job = text[text.index("\n  build-nightly-app:\n"):text.index("\n  resolve-nightly-cmux-tui-client:\n")]
        self.lookup = self.job[self.job.index("id: nightly-product\n"):self.job.index("      - name: Compute Xcode compilation cache key")]

    def steps(self) -> list[str]:
        return re.split(r"\n(?=      - name: )", self.job)

    def test_every_decide_flag_reaches_the_key(self):
        for name in fingerprint.NIGHTLY_PRODUCT_FLAGS:
            with self.subTest(flag=name):
                # Read through YAML: nightly.yml shares a repeated value as an anchor (`&same-...`, `*same-...`).
                self.assertEqual(self.lookup_env().get(f"NIGHTLY_PRODUCT_{name.upper()}"),
                                 f"${{{{ needs.decide.outputs.{name} }}}}")

    def lookup_env(self) -> dict:
        doc = _parse_yaml_text(nightly_source())
        step = next(s for s in doc["jobs"]["build-nightly-app"]["steps"] if s.get("id") == "nightly-product")
        return {k: str(v).strip() for k, v in (step.get("env") or {}).items()}

    def test_skipped_steps_read_no_unkeyed_decide_output(self):
        condition = self.lookup.splitlines()[1]
        # The lookup runs only for push builds that are not fast, build-only or notary tests.
        for excluded in ("fast_build", "build_only", "notary_test", "notary_probe"):
            self.assertIn(f"needs.decide.outputs.{excluded} != 'true'", condition)
        self.assertIn("github.event_name == 'push'", condition)
        self.assertIn("github.ref == 'refs/heads/nightly-next'", condition)
        # cold_cache only chooses local versus shared compiler-cache transport;
        # both produce the same compiled inputs, so it does not key the product.
        # notary_probe never reaches a lookup (the condition above), and profile_channel is
        # derived from notary_probe, track and channel ('' on nightly-next), so neither can
        # change a reused app without changing its key.
        allowed = set(fingerprint.NIGHTLY_PRODUCT_FLAGS) | {
            "fast_build", "build_only", "should_publish", "cold_cache", "notary_probe", "profile_channel"}
        skipped = [step for step in self.steps() if "steps.nightly-product.outputs.hit != 'true'" in step]
        self.assertGreaterEqual(len(skipped), 15)
        for step in skipped:
            for output in re.findall(r"needs\.decide\.outputs\.([a-z_]+)", step):
                with self.subTest(step=step.splitlines()[0].strip(), output=output):
                    self.assertIn(output, allowed)
            # A repository variable in a skipped step would change the app without changing the key. The golden
            # shadow's token steps (#79219) read CMUX_BOT_APP_ID only to choose whether to mint a read token for the
            # shadow comparison; the shadow never changes the built app.
            shadow_token = "golden-shadow-token" in step or "Mint the golden shadow's read token" in step
            with self.subTest(step=step.splitlines()[0].strip()):
                self.assertEqual([v for v in re.findall(r"vars\.[A-Z0-9_]+", step)
                                  if not (shadow_token and v == "vars.CMUX_BOT_APP_ID")], [])

    def test_only_a_recordable_build_packs_and_uploads(self):
        steps = {step.splitlines()[0].strip(): step for step in self.steps()}
        self.assertIn("steps.nightly-product.outputs.record == 'true'", steps["- name: Pack the nightly app for reuse"])
        self.assertIn("steps.nightly-product-pack.outputs.archive != ''", steps["- name: Upload the nightly app for reuse"])
        self.assertIn("steps.nightly-product-upload.outcome == 'success'", steps["- name: Upload the nightly app record"])

    def test_the_xcodebuild_step_is_skipped_on_a_hit(self):
        # Read through YAML: the step's if may be a shared anchor (`if: *same-if-1`).
        doc = _parse_yaml_text(nightly_source())
        build = next(s for s in doc["jobs"]["build-nightly-app"]["steps"] if s.get("name") == "Build nightly app (Release)")
        self.assertIn("steps.nightly-product.outputs.hit != 'true'", str(build.get("if")))

    def test_only_nightly_yml_uses_the_nightly_lane(self):
        # The nightly's build-nightly-app job may live in nightly-build-app.yml, the reusable workflow nightly.yml calls.
        nightly = {"nightly.yml", "nightly-build-app.yml"}
        users = set()
        for workflow in (ROOT / ".github/workflows").glob("*.y*ml"):
            text = workflow.read_text()
            if "nightly-release-product.sh" in text or "cmux-nightly-next-release-product-" in text:
                users.add(workflow.name)
        self.assertTrue(users, "no workflow uses the nightly lane")
        self.assertLessEqual(users, nightly)


if __name__ == "__main__":
    unittest.main()
