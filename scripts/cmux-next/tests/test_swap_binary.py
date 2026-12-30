#!/usr/bin/env python3
"""swap-binary.sh: what a swap carries, how it puts a build into a copy, and side-instance.sh make --swap.

plutil, PlistBuddy, codesign, xattr and defaults are stand-ins, so this runs anywhere with bash, git and python3:
    python3 scripts/cmux-next/tests/test_swap_binary.py
"""

import os
import plistlib
import shutil
import subprocess
import tempfile
import textwrap
import unittest
from pathlib import Path

import importlib.util as _git_fixture_importlib

# tests/git_fixture_env.py turns off git's background maintenance in temp repos.
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", Path(__file__).resolve().parents[3] / "tests" / "git_fixture_env.py")
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[3]
TOOL = ROOT / "scripts/cmux-next/swap-binary.sh"
SIDE = ROOT / "scripts/cmux-next/side-instance.sh"

PLUTIL = textwrap.dedent('''\
    #!/usr/bin/env python3
    import plistlib, sys
    # plutil -extract KEY raw -o - FILE
    key, path = sys.argv[2], sys.argv[-1]
    v = plistlib.load(open(path, "rb"))
    for k in key.split("."):
        if not isinstance(v, dict) or k not in v: sys.exit(1)
        v = v[k]
    print(v)
''')
# Print, Set, Add and Delete on :a:b:0 paths (tests/test_side_instance_remake_clears_old_identity.py's stand-in).
BUDDY = (ROOT / "tests/test_side_instance_remake_clears_old_identity.py").read_text().split("BUDDY = textwrap.dedent('''\\\n")[1].split("''')")[0]


class SwapBinaryTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="swap-binary-"))
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        bin_dir = self.tmp / "bin"
        bin_dir.mkdir()
        self.codesign_log = self.tmp / "codesign.log"
        tools = {"plutil": PLUTIL, "PlistBuddy": textwrap.dedent(BUDDY),
                 "codesign": f"#!/bin/sh\necho \"$*\" >>'{self.codesign_log}'\nexit 0\n",
                 "xattr": "#!/bin/sh\nexit 0\n", "defaults": "#!/bin/sh\nexit 0\n"}
        for tool, body in tools.items():
            (bin_dir / tool).write_text(body)
            (bin_dir / tool).chmod(0o755)
        self.env = {**os.environ, "HOME": str(self.tmp / "home"), "CMUX_SIDE_ROOT": str(self.tmp / "side"),
                    "SWAP_BINARY_PLUTIL": str(bin_dir / "plutil"), "SIDE_INSTANCE_PLISTBUDDY": str(bin_dir / "PlistBuddy"),
                    "PATH": f"{bin_dir}:{os.environ['PATH']}"}

    def run_tool(self, *args, stdin=None, check=True):
        r = subprocess.run(["bash", str(TOOL), *map(str, args)], env=self.env, input=stdin, text=True, capture_output=True)
        if check:
            self.assertEqual(r.returncode, 0, r.stderr)
        return r

    def nightly(self) -> Path:
        app = self.tmp / "cmux NIGHTLY.app"
        (app / "Contents/MacOS").mkdir(parents=True)
        (app / "Contents/MacOS/cmux").write_text("nightly exe")
        res = app / "Contents/Resources"
        (res / "CmuxNext_CmuxNextApp.bundle").mkdir(parents=True)
        (res / "CmuxNext_CmuxNextApp.bundle/old.txt").write_text("old")
        (res / "CmuxNext_Kept.bundle").mkdir()
        (res / "cmux-symbols.bin").write_text("old symbols")
        (app / "Contents/Frameworks/Sentry.framework").mkdir(parents=True)
        (app / "Contents/Frameworks/Sentry.framework/Sentry").write_text("nightly sentry")
        (res / "CmuxNext_CmuxNextApp.bundle/agent-pane").mkdir()
        (res / "CmuxNext_CmuxNextApp.bundle/agent-pane/index.html").write_text("built web")
        (res / "web").mkdir()
        (res / "web/index.html").write_text("web")
        with open(app / "Contents/Info.plist", "wb") as f:
            plistlib.dump({"CFBundleIdentifier": "com.cmuxterm.app.nightly", "CFBundleExecutable": "cmux",
                           "CFBundleVersion": "4424316677601", "CMUXCommit": "a" * 40}, f)
        return app

    def overlay(self) -> Path:
        out = self.tmp / "build"
        c = out / "app/Contents"
        (c / "MacOS").mkdir(parents=True)
        (c / "MacOS/cmux").write_text("head exe")
        (c / "Resources/CmuxNext_CmuxNextApp.bundle").mkdir(parents=True)
        (c / "Resources/CmuxNext_CmuxNextApp.bundle/new.txt").write_text("new")
        (c / "Resources/CmuxNext_Added.bundle").mkdir()
        (c / "Resources/cmux-symbols.bin").write_text("new symbols")
        (c / "Frameworks/Iroh.framework").mkdir(parents=True)
        (c / "Frameworks/Iroh.framework/Iroh").write_text("iroh")
        (c / "Frameworks/Sentry.framework").mkdir()
        (c / "Frameworks/Sentry.framework/Sentry").write_text("built sentry")
        return out

    def test_check_paths_names_what_a_swap_cannot_carry(self):
        paths = ["Packages/macOS/CmuxNext/Sources/CmuxNextApp/CmuxNextApp.swift",
                 "Packages/macOS/CmuxNext/app-ffi-pin.json", "Packages/Shared/CmuxTheme/Sources/CmuxTheme/AppTheme.swift",
                 "App/main.swift", "docs/cmux-next/live-code.md", "scripts/measure/launch-ready.sh", "tests/test_x.py",
                 "Packages/iOS/CmuxMobileRPC/Sources/X.swift", "cmux-next-ios/App.swift", "README.md",
                 # not carried
                 "Resources/Info.plist", "cmux.next-dev.entitlements", "cmux.xcodeproj/project.pbxproj",
                 "cmux-tui/src/main.rs", "webviews/src/app.tsx", "ghostty-next", "scripts/cmux-next/bundle-acpmux.sh",
                 "scripts/cmux-next/embed-cef.sh", "scripts/strip-release-bundle.sh", "Native/OptChat/x.rs",
                 "Packages/macOS/CmuxNext/Sources/CmuxNextServerHelper/Server.swift",
                 "Packages/macOS/CmuxNext/Sources/CmuxNextCompat/Mutex.swift", "Packages/macOS/CmuxNext/CEFShim/shim.cc",
                 "Packages/macOS/CmuxNext/Sources/CmuxNextBrowser/CEF/Shim/cmux_cef_shim.h",
                 "Packages/macOS/CmuxComputerUseHelper/Sources/main.swift", "Packages/macOS/CmuxRemote/Package.swift"]
        r = self.run_tool("check-paths", stdin="\n".join(paths) + "\n")
        self.assertEqual(r.stdout.split(), paths[10:])

    def test_wrapper_links_with_the_app_targets_release_flags(self):
        if not (ROOT / "cmux.xcodeproj/project.pbxproj").exists() or not (ROOT / "App/main.swift").exists():
            self.skipTest("a sparse checkout without the project")
        r = self.run_tool("wrapper", ROOT, self.tmp / "wrapper")
        manifest = (self.tmp / "wrapper/Package.swift").read_text()
        # Not "-no_exported_symbols": since #44204 the app's code is in CmuxNextApp.framework behind a stub, and the
        # Release configuration no longer sets LD_EXPORT_SYMBOLS = NO (Packages/macOS/CmuxNext/Package.swift,
        # appFrameworkLinkerSettings, says why). The row below covers that setting.
        for flag in ('"-objc_stubs_small"', '"@executable_path/../Frameworks"', '"Carbon"'):
            self.assertIn(flag, manifest)
        self.assertIn('.macOS("14.0")', manifest)
        self.assertIn("link flags", r.stderr)

    def test_wrapper_exports_no_symbols_only_when_the_release_configuration_says_so(self):
        """-no_exported_symbols comes only from Release's LD_EXPORT_SYMBOLS = NO: the Release block, not Debug's."""
        def project(debug: str, release: str) -> str:
            block = ("\t\t{id} /* {name} */ = {{\n\t\t\tisa = XCBuildConfiguration;\n\t\t\tbuildSettings = {{\n{more}"
                     "\t\t\t\tOTHER_LDFLAGS = (\n\t\t\t\t\t\"-lc++\",\n\t\t\t\t);\n\t\t\t\tPRODUCT_NAME = cmux;\n"
                     "\t\t\t}};\n\t\t\tname = {name};\n\t\t}};\n")
            return block.format(id="A1", name="Debug", more=debug) + block.format(id="A2", name="Release", more=release)

        off = "\t\t\t\tLD_EXPORT_SYMBOLS = NO;\n"
        for name, debug, release, wanted in (("release", "", off, True), ("neither", "", "", False),
                                             ("debug-only", off, "", False)):
            with self.subTest(name):
                src = self.tmp / f"src-{name}"
                (src / "App").mkdir(parents=True)
                (src / "App/main.swift").write_text("// stub\n")
                (src / "cmux.xcodeproj").mkdir()
                (src / "cmux.xcodeproj/project.pbxproj").write_text(project(debug, release))
                (src / "Packages/macOS/CmuxNext").mkdir(parents=True)
                (src / "Packages/macOS/CmuxNext/Package.resolved").write_text('{"pins": [], "version": 3}\n')
                self.run_tool("wrapper", src, self.tmp / f"wrapper-{name}")
                manifest = (self.tmp / f"wrapper-{name}/Package.swift").read_text()
                self.assertIn('"-lc++"', manifest)
                self.assertEqual('"-no_exported_symbols"' in manifest, wanted, manifest)

    def test_check_refuses_a_diff_that_touches_the_project(self):
        repo = self.tmp / "repo"
        repo.mkdir()
        git = lambda *a: subprocess.run(["git", "-C", str(repo), *a], check=True, capture_output=True, text=True,
                                        env=git_fixture_env.fixture_env()).stdout.strip()
        git("init", "-q")
        git("config", "user.email", "t@example.com"); git("config", "user.name", "t")
        (repo / "App").mkdir(); (repo / "App/main.swift").write_text("1")
        git("add", "-A"); git("commit", "-qm", "base")
        base = git("rev-parse", "HEAD")
        (repo / "App/main.swift").write_text("2")
        git("commit", "-qam", "swift"); swift = git("rev-parse", "HEAD")
        (repo / "cmux.xcodeproj").mkdir(); (repo / "cmux.xcodeproj/project.pbxproj").write_text("x")
        git("add", "-A"); git("commit", "-qm", "project"); project = git("rev-parse", "HEAD")
        # A file moved from what a swap cannot carry into a package: both paths count (no rename detection).
        (repo / "Resources").mkdir(); (repo / "Resources/Info.plist").write_text("plist " * 40)
        git("add", "-A"); git("commit", "-qm", "plist"); plist = git("rev-parse", "HEAD")
        (repo / "Packages").mkdir(); git("mv", "Resources/Info.plist", "Packages/Info.plist")
        git("commit", "-qm", "move"); moved = git("rev-parse", "HEAD")
        r = self.run_tool("check", plist, moved, "--repo", repo, check=False)
        self.assertEqual(r.returncode, 3)
        self.assertIn("not carried: Resources/Info.plist", r.stderr)
        self.run_tool("check", base, swift, "--repo", repo)
        r = self.run_tool("check", base, project, "--repo", repo, check=False)
        self.assertEqual(r.returncode, 3)
        self.assertIn("not carried: cmux.xcodeproj/project.pbxproj", r.stderr)

    def test_place_replaces_the_executable_and_merges_bundles(self):
        app = self.nightly()
        copy = self.tmp / "copy/cmux NIGHTLY.app"
        shutil.copytree(app, copy)
        r = self.run_tool("place", copy, self.overlay())
        self.assertEqual((copy / "Contents/MacOS/cmux").read_text(), "head exe")
        bundle = copy / "Contents/Resources/CmuxNext_CmuxNextApp.bundle"
        # Merged: the build's files over the nightly's, so the web output only the nightly's bundle has stays.
        self.assertEqual(sorted(p.name for p in bundle.iterdir()), ["agent-pane", "new.txt", "old.txt"])
        self.assertEqual((bundle / "agent-pane/index.html").read_text(), "built web")
        # A framework the nightly lacks is added; one it ships stays the nightly's.
        self.assertEqual((copy / "Contents/Frameworks/Iroh.framework/Iroh").read_text(), "iroh")
        self.assertEqual((copy / "Contents/Frameworks/Sentry.framework/Sentry").read_text(), "nightly sentry")
        self.assertTrue((copy / "Contents/Resources/CmuxNext_Kept.bundle").is_dir())
        self.assertTrue((copy / "Contents/Resources/CmuxNext_Added.bundle").is_dir())
        self.assertEqual((copy / "Contents/Resources/web/index.html").read_text(), "web")
        self.assertIn("replaced=MacOS/cmux,Resources/CmuxNext_CmuxNextApp.bundle,Resources/cmux-symbols.bin", r.stdout)
        self.assertIn("added=Resources/CmuxNext_Added.bundle,Frameworks/Iroh.framework", r.stdout)
        self.assertEqual((app / "Contents/MacOS/cmux").read_text(), "nightly exe")  # the original untouched
        diff = self.run_tool("diff", app, copy).stdout.splitlines()
        self.assertIn("changed Contents/MacOS/cmux", diff)
        self.assertIn("added Contents/Resources/CmuxNext_CmuxNextApp.bundle/new.txt", diff)
        self.assertIn("added Contents/Frameworks/Iroh.framework/Iroh", diff)
        self.assertNotIn("removed Contents/Resources/CmuxNext_CmuxNextApp.bundle/agent-pane/index.html", diff)
        self.assertFalse(any("web/" in line or "Info.plist" in line for line in diff))

    def test_place_replaces_a_framework_built_from_the_commits_packages(self):
        # cmux#78469's look (2026-12-10): the app's code is CmuxNextApp.framework and the executable a stub that loads it.
        # place kept the nightly's framework, so the head's copy ran NIGHTLY's Swift: no debug.* method on a bench
        # build, settings.set and the tab strip as NIGHTLY's. One build lists in own-frameworks.txt is the commit's.
        app = self.nightly()
        (app / "Contents/Frameworks/CmuxNextApp.framework").mkdir(parents=True)
        (app / "Contents/Frameworks/CmuxNextApp.framework/CmuxNextApp").write_text("nightly swift")
        (app / "Contents/Frameworks/CmuxNextApp.framework/stale").write_text("nightly only")
        copy = self.tmp / "copy/cmux NIGHTLY.app"
        shutil.copytree(app, copy)
        out = self.overlay()
        (out / "app/Contents/Frameworks/CmuxNextApp.framework").mkdir()
        (out / "app/Contents/Frameworks/CmuxNextApp.framework/CmuxNextApp").write_text("head swift")
        (out / "own-frameworks.txt").write_text("CmuxNextApp.framework\n")
        r = self.run_tool("place", copy, out)
        fw = copy / "Contents/Frameworks/CmuxNextApp.framework"
        self.assertEqual((fw / "CmuxNextApp").read_text(), "head swift")
        self.assertFalse((fw / "stale").exists())  # replaced whole, never merged over the nightly's
        self.assertEqual((copy / "Contents/Frameworks/Sentry.framework/Sentry").read_text(), "nightly sentry")
        self.assertIn("Frameworks/CmuxNextApp.framework", r.stdout.split("replaced=")[1].split(" added=")[0])
        self.assertEqual((app / "Contents/Frameworks/CmuxNextApp.framework/CmuxNextApp").read_text(), "nightly swift")

    def test_place_keeps_the_nightlys_framework_when_the_build_names_none_its_own(self):
        # An overlay from before own-frameworks.txt (or a tarball without it) keeps the old rule: the nightly's stays.
        app = self.nightly()
        (app / "Contents/Frameworks/CmuxNextApp.framework").mkdir(parents=True)
        (app / "Contents/Frameworks/CmuxNextApp.framework/CmuxNextApp").write_text("nightly swift")
        copy = self.tmp / "copy/cmux NIGHTLY.app"
        shutil.copytree(app, copy)
        out = self.overlay()
        (out / "app/Contents/Frameworks/CmuxNextApp.framework").mkdir()
        (out / "app/Contents/Frameworks/CmuxNextApp.framework/CmuxNextApp").write_text("head swift")
        self.run_tool("place", copy, out)
        self.assertEqual((copy / "Contents/Frameworks/CmuxNextApp.framework/CmuxNextApp").read_text(), "nightly swift")

    def test_build_names_package_frameworks_as_its_own(self):
        text = TOOL.read_text()
        self.assertIn('[[ "$b" != "$products/PackageFrameworks/"* ]] || echo "$fw" >> "$out/own-frameworks.txt"', text)

    def folding_locale(self):
        """A UTF-8 locale whose bash globs fold case (cmux-symbols.bin before CmuxNext_*), or None."""
        probe = self.tmp / "collate-probe"
        probe.mkdir(exist_ok=True)
        for name in ("CmuxNext_A.bundle", "cmux-symbols.bin"):
            (probe / name).touch()
        for loc in ("en_US.UTF-8", "en_US.utf8", "C.UTF-8"):
            env = {k: v for k, v in os.environ.items() if not k.startswith("LC_")}
            env.update(LANG=loc, LC_COLLATE=loc)
            out = subprocess.run(["bash", "-c", 'cd "$1" && echo *', "-", str(probe)], env=env,
                                 text=True, capture_output=True).stdout.split()
            if out == ["cmux-symbols.bin", "CmuxNext_A.bundle"]:
                return loc
        return None

    # SB-PLACE: in a UTF-8 locale bash's globs fold case, so place met cmux-symbols.bin before
    # CmuxNext_CmuxNextApp.bundle and listed them out of order. The other place test runs in the runner's
    # locale (C on CI), where the order holds without the fix, so it passed with the fix removed (run
    # 44827601922, 2026-11-21). This one forces a folding locale, also through LC_ALL, which overrides a
    # function's LC_COLLATE: `local LC_COLLATE=C` alone still listed them out of order there.
    def test_place_lists_in_byte_order_in_a_case_folding_locale(self):
        loc = self.folding_locale()
        if loc is None:
            self.skipTest("no locale on this host folds case in bash globs")
        base = {k: v for k, v in self.env.items() if not k.startswith("LC_")}
        app, overlay = self.nightly(), self.overlay()
        for label, extra in (("LANG/LC_COLLATE", {"LANG": loc, "LC_COLLATE": loc}), ("LC_ALL", {"LC_ALL": loc})):
            with self.subTest(locale=label):
                copy = self.tmp / f"copy-{label.replace('/', '-')}/cmux NIGHTLY.app"
                shutil.copytree(app, copy)
                self.env = {**base, **extra}
                r = self.run_tool("place", copy, overlay)
                self.assertIn("replaced=MacOS/cmux,Resources/CmuxNext_CmuxNextApp.bundle,Resources/cmux-symbols.bin",
                              r.stdout, f"{label}={loc}")

    def test_place_refuses_an_installed_app_and_a_missing_overlay(self):
        r = self.run_tool("place", self.nightly(), self.tmp / "nothing", check=False)
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("no overlay", r.stderr)

    def test_side_instance_make_swap_places_before_the_seal(self):
        app = self.nightly()
        r = subprocess.run(["bash", str(SIDE), "make", "sb-head", "--from", str(app), "--swap", str(self.overlay())],
                           env=self.env, text=True, capture_output=True)
        self.assertEqual(r.returncode, 0, r.stderr)
        copy = Path(subprocess.run(["bash", str(SIDE), "path", "sb-head"], env=self.env, text=True,
                                   capture_output=True, check=True).stdout.strip())
        self.assertEqual((copy / "Contents/MacOS/cmux").read_text(), "head exe")
        with open(copy / "Contents/Info.plist", "rb") as f:
            self.assertTrue(plistlib.load(f)["CFBundleIdentifier"].startswith("com.cmuxterm.app.nightly.side-sb-head-"))
        signs = self.codesign_log.read_text().splitlines()
        self.assertTrue(any(line.startswith("--force --sign -") and line.endswith(str(copy)) for line in signs), signs)
        self.assertTrue(any(line.startswith("--verify --strict") for line in signs), signs)

    def test_fetch_local_brings_a_commit_only_a_blobless_shallow_checkout_has(self):
        # ui-proof-look.sh step 982cd260 (#64687): the look's commit-tree of the head onto the nightly's commit lives
        # only in the step checkout (shallow, blob:none), and its upload-pack never lazy-fetches, so a plain fetch
        # from it died ("could not fetch ... from promisor remote") and GitHub answered "not our ref".
        env = git_fixture_env.without_auto_maintenance(dict(self.env))
        env.update({"GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
                    "GIT_COMMITTER_EMAIL": "t@t", "GIT_CONFIG_NOSYSTEM": "1"})

        def git(*args, cwd=None, check=True, stdin=None):
            r = subprocess.run(["git", *args], cwd=cwd, env=env, text=True, input=stdin, capture_output=True)
            if check:
                self.assertEqual(r.returncode, 0, f"git {args}: {r.stderr}")
            return r

        origin = self.tmp / "origin"
        git("init", "-q", "-b", "main", str(origin))
        for k, v in (("uploadpack.allowFilter", "true"), ("uploadpack.allowAnySHA1InWant", "true")):
            git("-C", str(origin), "config", k, v)
        (origin / "deep/er").mkdir(parents=True)
        for i in range(5):
            (origin / f"f{i}.txt").write_text(f"base {i}\n")
        (origin / "deep/er/x.txt").write_text("deep\n")
        git("-C", str(origin), "add", "-A")
        git("-C", str(origin), "commit", "-qm", "base")
        git("-C", str(origin), "branch", "fork")
        (origin / "f0.txt").write_text("nightly\n")
        git("-C", str(origin), "commit", "-qam", "nightly")
        nightly = git("-C", str(origin), "rev-parse", "HEAD").stdout.strip()
        git("-C", str(origin), "checkout", "-q", "fork")
        (origin / "f1.txt").write_text("head\n")
        (origin / "deep/er/x.txt").write_text("head deep\n")
        git("-C", str(origin), "commit", "-qam", "head")
        head = git("-C", str(origin), "rev-parse", "HEAD").stdout.strip()
        fork = git("-C", str(origin), "rev-parse", "fork~1").stdout.strip()
        url = f"file://{origin}"

        step = self.tmp / "step"
        git("clone", "-q", "--filter=blob:none", "--no-checkout", "--depth=1", "-b", "main", url, str(step))
        git("-C", str(step), "fetch", "-q", "--depth=2", "origin", head)
        tree = git("-C", str(step), "merge-tree", "--write-tree", "--no-messages", f"--merge-base={fork}",
                   nightly, head).stdout.strip()
        onto = git("-C", str(step), "commit-tree", tree, "-p", nightly, "-m", "onto").stdout.strip()

        # The control: a plain fetch of it from the step checkout, as swap-binary did, fails.
        control = self.tmp / "control"
        git("init", "-q", str(control))
        plain = git("-C", str(control), "fetch", "-q", "--no-tags", "--no-recurse-submodules", str(step), onto,
                    check=False)
        self.assertNotEqual(plain.returncode, 0, "the fixture no longer reproduces the step checkout's refusal")

        src = self.tmp / "src"
        git("init", "-q", str(src))
        r = subprocess.run(["bash", str(TOOL), "fetch-local", str(src), str(step), onto],
                           env={**env, "CMUX_SWAP_BINARY_FETCH_URL": url}, text=True, capture_output=True)
        self.assertEqual(r.returncode, 0, r.stderr)
        git("-C", str(src), "checkout", "-q", "--detach", onto)
        self.assertEqual((src / "f0.txt").read_text(), "nightly\n")
        self.assertEqual((src / "f1.txt").read_text(), "head\n")
        self.assertEqual((src / "deep/er/x.txt").read_text(), "head deep\n")

    def test_fetches_never_recurse_into_submodules(self):
        # A fetch of one commit still fetches, per submodule, every pin in the history it brings in; one gone
        # ghostty pin (51cad05, "not our ref") failed cmux#60058's launch-ready measurement after 17 h queued.
        import re
        fetches = [line for line in TOOL.read_text().splitlines() if re.search(r"git (-C \S+ )?fetch ", line)]
        self.assertTrue(fetches)
        for line in fetches:
            self.assertIn("--no-recurse-submodules", line)


    def test_default_swap_binary_root_prefers_explicit_then_ci_shared_cache_then_home(self):
        script = rf"""
            set -euo pipefail
            eval "$(awk '/^default_swap_binary_root\(\) \{{/ {{p=1}} p {{print}} p && /^\}}/ {{exit}}' '{TOOL}')"
            default_swap_binary_root ""
            default_swap_binary_root "-live-code"
        """
        base_env = {"PATH": os.environ["PATH"], "HOME": "/tmp/ephem-home"}
        r_home = subprocess.run(["bash", "-c", script], env=base_env, text=True, capture_output=True, check=True)
        self.assertEqual(r_home.stdout.splitlines(), [
            "/tmp/ephem-home/Library/Caches/cmux-next/swap-binary",
            "/tmp/ephem-home/Library/Caches/cmux-next/swap-binary-live-code",
        ])
        r_ci = subprocess.run(["bash", "-c", script],
                              env={**base_env, "CI_SHARED_CACHE_DIR": "/shared/cache/"},
                              text=True, capture_output=True, check=True)
        self.assertEqual(r_ci.stdout.splitlines(), [
            "/shared/cache/cmux-next/swap-binary",
            "/shared/cache/cmux-next/swap-binary-live-code",
        ])
        r_exp = subprocess.run(["bash", "-c", script],
                               env={**base_env, "CI_SHARED_CACHE_DIR": "/shared/cache",
                                    "CMUX_SWAP_BINARY_ROOT": "/explicit/root"},
                               text=True, capture_output=True, check=True)
        self.assertEqual(r_exp.stdout.splitlines(), ["/explicit/root", "/explicit/root"])


if __name__ == "__main__":
    unittest.main()
