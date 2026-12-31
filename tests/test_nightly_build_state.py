#!/usr/bin/env python3
"""A trusted NEXT worker keeps its package checkouts and compilation cache, never its build state.

An incremental Xcode build can keep stale autolink and force-load data in
objects it did not recompile after the module graph changed, so a shipped build
starts from an empty DerivedData even on a worker that kept one before. The one
exception is the dedicated nightly-next builder, which builds each tip on its kept
DerivedData and starts clean on the rules nightly_build_state.py lists.
"""
import fcntl
import json
import os
import shlex
import time
import re
import shutil
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'scripts/ci'))
import nightly_build_state as state
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
from nightly_workflow_text import nightly_source  # noqa: E402  (nightly.yml with build-nightly-app put back)
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)


class NightlyBuildState(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.workspace = self.root / 'src'
        self.workspace.mkdir()
        self.home = self.root / 'home'

    def prepare(self, runner='cmux15-glaeda', toolchain='Xcode 26.6'):
        return state.prepare(self.workspace, self.home, runner, 'nightly-next', toolchain)

    def retained(self, runner='cmux15-glaeda'):
        return self.home / 'Library/Caches/cmux-nightly-next' / runner

    def test_kept_build_state_is_deleted_and_package_checkouts_stay(self):
        # State that an earlier revision of this script retained, for this
        # toolchain and for an older one, and linked into the workspace.
        for identity in ('current', 'older-xcode'):
            for path in ('DerivedData/Build/Intermediates.noindex/build.db',
                         'DerivedData/Build/Products/Release/cmux.app/binary',
                         'DerivedData/cmux-nightly-inputs.json'):
                target = self.retained() / identity / path
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_text('stale')
        (self.workspace / 'build-universal').symlink_to(self.retained() / 'current/DerivedData')

        self.assertTrue(self.prepare())
        checkout = self.workspace / '.spm-cache/checkouts/pkg/source.swift'
        checkout.parent.mkdir(parents=True)
        checkout.write_text('kept')
        derived = self.workspace / 'build-universal'
        (derived / 'Build').mkdir()
        (derived / 'Build/object.o').write_text('built by this job')
        cas = derived / 'CompilationCache.noindex/v1.1/data'
        cas.parent.mkdir(parents=True)
        cas.write_text('content-keyed')

        # Checkout's clean drops the workspace links; the next job prepares again.
        (self.workspace / '.spm-cache').unlink()
        self.assertTrue(self.prepare())

        self.assertFalse(derived.is_symlink())
        self.assertEqual([path.name for path in derived.iterdir()], ['CompilationCache.noindex'])
        self.assertTrue((derived / 'CompilationCache.noindex').is_symlink())
        self.assertEqual(cas.read_text(), 'content-keyed')
        self.assertEqual(sorted(self.retained().glob('*/DerivedData')), [])
        self.assertEqual(checkout.read_text(), 'kept')

    def test_host_product_handoff_reports_clone_and_copy_without_aliasing(self):
        host = self.root / 'host'
        source = host / 'DerivedData/Build/Products/Release/cmux.app/binary'
        source.parent.mkdir(parents=True)
        source.write_text('original')
        destination = self.workspace / 'build-universal/Build/Products/Release/cmux.app/binary'

        def simulate_clone(source_dir, target_dir):
            state.shutil.copytree(source_dir, target_dir, symlinks=True)
            return True

        for method in ('clone', 'copy'):
            with self.subTest(method=method):
                helper = mock.Mock()
                if method == 'clone':
                    helper.clone_directory.side_effect = simulate_clone
                else:
                    helper.clone_directory.return_value = False
                with mock.patch.dict(sys.modules, {'apfs_clone': helper}), mock.patch('builtins.print') as output:
                    state.finish_host(host, self.workspace, self.home, 'runner')
                helper.clone_directory.assert_called_once()
                line = output.call_args.args[0]
                self.assertRegex(line, rf'^NEXT host product handoff: method={method} cleanup_seconds=\d+\.\d{{3}} '
                                       r'clone_attempt_seconds=\d+\.\d{3} fallback_copy_seconds=\d+\.\d{3}$')
                if method == 'clone':
                    self.assertTrue(line.endswith('fallback_copy_seconds=0.000'))
                self.assertEqual(destination.read_text(), 'original')
                destination.write_text('changed by packaging')
                self.assertEqual(source.read_text(), 'original')

    def test_hosted_and_classic_do_not_acquire_next_state(self):
        self.assertFalse(self.prepare(runner='blacksmith-12vcpu-macos-26-1'))
        self.assertFalse(state.prepare(self.workspace, self.home, 'cmux15-glaeda', 'nightly', 'Xcode 26.6'))
        self.assertFalse((self.workspace / 'build-universal').exists())
        self.assertFalse((self.workspace / '.spm-cache').exists())



class DedicatedBuilder(unittest.TestCase):
    RUNNER = 'cmux7s-mac-mini-glaeda-nightly-next'
    WORKFLOW = ('jobs:\n  build-nightly-app:\n    steps:\n      - name: Start\n        run: echo\n'
                '      - name: Build nightly app (Release)\n        run: xcodebuild OTHER_SWIFT_FLAGS={flags}\n'
                '      - name: Bundle\n        run: echo {{other}}\n')

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.workspace = self.root / 'src'
        self.home = self.root / 'home'
        self.workspace.mkdir()
        self.git('init', '-q')
        self.commit({'Sources/a.swift': 'let a = 1\n', 'Package.resolved': '{}\n',
                     'Packages/macOS/CmuxNext/Package.swift': '// initial package graph\n',
                     state.BUILD_WORKFLOW: self.WORKFLOW.format(flags='-DCMUX_A')})
        saved = {name: os.environ.pop(name) for name in state.BUILD_SETTINGS if name in os.environ}
        self.addCleanup(os.environ.update, saved)
        self.outputs = self.root / 'out'
        os.environ['GITHUB_OUTPUT'] = str(self.outputs)
        self.addCleanup(os.environ.pop, 'GITHUB_OUTPUT', None)

    def kept_tree(self):
        return self.home / state.STATE_ROOT / state.state_key(self.RUNNER)

    def git(self, *args):
        return subprocess.run(['git', '-C', str(self.workspace), '-c', 'user.name=t', '-c', 'user.email=t@t', *args],
                              check=True, capture_output=True, text=True).stdout

    def commit(self, files):
        for name, text in files.items():
            path = self.workspace / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text)
        self.git('add', '-A')
        self.git('commit', '-qm', 'x')

    def build(self, toolchain='Xcode 26.6', finish=True):
        self.outputs.write_text('')
        self.assertTrue(state.prepare(self.workspace, self.home, self.RUNNER, 'nightly-next', toolchain))
        derived = self.workspace / 'build-universal'
        self.assertTrue(derived.is_symlink())
        app = derived / 'Build/Products/Release/cmux.app/Contents'
        object_file = derived / 'Build/Intermediates.noindex/a.o'
        mode = self.outputs.read_text().strip()
        kept_object = object_file.exists()
        kept_app = app.exists()
        object_file.parent.mkdir(parents=True, exist_ok=True)
        object_file.write_text('compiled')
        app.mkdir(parents=True, exist_ok=True)
        (app / 'added-after-build').write_text('a later step put this here')
        if finish:
            self.assertTrue(state.mark_built(self.workspace, self.home, self.RUNNER))
        # The warm checkout's git clean drops the workspace links between jobs.
        derived.unlink()
        (self.workspace / '.spm-cache').unlink()
        return mode, kept_object, kept_app

    def test_the_first_build_is_clean_and_the_next_builds_on_it(self):
        self.assertEqual(self.build()[:2], ('mode=clean', False))
        self.commit({'Sources/a.swift': 'let a = 2\n'})
        mode, kept_object, kept_app = self.build()
        self.assertEqual((mode, kept_object), ('mode=incremental', True))
        # The app bundle is rebuilt each time, so what a later step added never ships again.
        self.assertFalse(kept_app)

    def test_a_package_manifest_rebuilds_affected_targets_incrementally(self):
        # SwiftPM feeds the changed manifest into its package graph and Xcode recompiles the affected target.
        # The kept DerivedData remains available for unrelated targets, so a manifest-only edit must not force a
        # whole-app clean build. Package.resolved remains a clean trigger because it can move every package binary.
        self.build()
        self.commit({'Packages/macOS/CmuxNext/Package.swift': '// initial package graph\n// add one dependency\n'})
        mode, kept_object, _ = self.build()
        self.assertEqual((mode, kept_object), ('mode=incremental', True))

    def test_package_tests_trees_feed_only_test_targets(self):
        """PACKAGE_TESTS skips Packages/*/*/Tests/: no product and no non-test target outside Tests/ may
        depend on a target whose sources live there, or a change there would reach the app."""
        import re
        for package in sorted(ROOT.glob('Packages/*/*/Package.swift')):
            text = package.read_text()
            pieces = re.split(r'\.(target|testTarget|executableTarget|binaryTarget|plugin|library|executable)\(', text)
            in_tests, others = set(), []
            for kind, body in zip(pieces[1::2], pieces[2::2]):
                name = re.search(r'name:\s*"([^"]+)"', body)
                path = re.search(r'path:\s*"([^"]+)"', body)
                if name is None:
                    continue
                if kind in ('library', 'executable'):
                    others.append((kind, name.group(1), body.split(')', 1)[0]))
                elif path and re.match(r'(\./)?Tests(/|$)', path.group(1)):
                    in_tests.add(name.group(1))
                elif kind != 'testTarget':
                    others.append((kind, name.group(1), body.split('swiftSettings')[0]))
            for kind, name, body in others:
                for target in in_tests:
                    with self.subTest(package=str(package.relative_to(ROOT)), target=name, depends_on=target):
                        self.assertNotRegex(body, rf'"{re.escape(target)}"')

    def test_a_malformed_kept_state_still_builds_on_the_kept_derived_data(self):
        state_file = self.kept_tree()
        for text in ('null', '[]', '"x"', '{'):
            with self.subTest(text=text):
                self.build()
                files = list(state_file.glob(f'*/{state.INCREMENTAL_STATE}'))
                self.assertEqual(len(files), 1)
                files[0].write_text(text)
                self.assertEqual(self.build()[:2], ('mode=incremental', True))

    def test_no_change_empties_the_kept_derived_data(self):
        """Leo, 2026-12-10: "but we should aim for 0 full rebuilds". Every change the old rules wiped for builds on the
        kept DerivedData; Xcode rebuilds in place what it reaches (checksum-only file system mode)."""
        self.build()
        changes = [
            {'Sources/a.swift': 'import Foundation\nlet a = 1\n'},
            {'Sources/b.swift': '@_exported import Bar\n', 'Sources/c.m': '#import <Foundation/Foundation.h>\n'},
            {'Sources/g.swift': '#if canImport(Baz)\nimport Baz\n#endif\n'},
            {'Packages/macOS/CmuxNext/Package.swift': '// changed\n', 'cmux.xcodeproj/project.pbxproj': '// changed\n'},
            {'Config/Release.xcconfig': 'X = 1\n', 'Sources/module.modulemap': 'module X {}\n'},
            {'Package.resolved': '{"pins": []}\n', 'cmux-tui/rust-toolchain.toml': '[toolchain]\n'},
            {'scripts/cmux-next/cef-manifest.json': '{"v": 2}\n', 'scripts/ci/fleet-compilation-cache.sh': 'echo\n'},
            {state.BUILD_WORKFLOW: self.WORKFLOW.format(flags='-DCMUX_B')},
        ]
        for files in changes:
            with self.subTest(files=sorted(files)):
                self.commit(files)
                mode, kept_object, _ = self.build()
                self.assertEqual((mode, kept_object), ('mode=incremental', True))
        for name, value in (('SWIFT_IMPORT_FLAGS', '-DCMUX_NO_BROWSER_IMPORT'), ('NIGHTLY_COMPILE_ARCHS', 'arm64')):
            with self.subTest(name=name), mock.patch.dict(os.environ, {name: value}):
                self.assertEqual(self.build()[:2], ('mode=incremental', True))
        self.assertEqual(self.build(toolchain='Xcode 26.7')[:2], ('mode=incremental', True))
        for index in range(12):
            self.commit({'Sources/a.swift': f'let a = {index}\n'})
            self.assertEqual(self.build()[0], 'mode=incremental')

    def test_an_unfinished_or_older_build_still_builds_on_the_kept_derived_data(self):
        self.build()
        self.build(finish=False)
        self.assertEqual(self.build()[:2], ('mode=incremental', True))
        # The resolver may build an older commit than the last one: Xcode rebuilds the files that differ.
        first = self.git('rev-parse', 'HEAD').strip()
        self.commit({'Sources/a.swift': 'import Foundation\nlet a = 9\n'})
        self.build()
        self.git('checkout', '-q', first)
        self.assertEqual(self.build()[:2], ('mode=incremental', True))

    def test_each_build_is_logged_for_the_clean_build_detector(self):
        self.build()
        self.commit({'Packages/macOS/CmuxNext/Package.swift': '// changed\n'})
        self.build()
        if state.flagged():
            # nightly-next-one's per-runner tree is only the host build root's fallback: prepare-host logs the build.
            self.assertFalse((self.kept_tree() / state.BUILD_LOG).exists())
            return
        lines = [json.loads(line) for line in (self.kept_tree() / state.BUILD_LOG).read_text().splitlines()]
        self.assertEqual([line['mode'] for line in lines], ['clean', 'incremental'])
        self.assertIn('no earlier build', lines[0]['why'])
        self.assertEqual(lines[1]['note'], '')

    def test_a_failed_checkpoint_write_never_fails_the_job(self):
        self.build(finish=False)
        derived = next(self.kept_tree().glob('*/DerivedData'))
        (self.workspace / 'build-universal').symlink_to(derived, target_is_directory=True)
        original = Path.write_text

        def refuse(path, *args, **kwargs):
            if path.name.endswith('.tmp'):
                raise OSError(28, 'No space left on device')
            return original(path, *args, **kwargs)

        with mock.patch.object(Path, 'write_text', refuse):
            self.assertFalse(state.mark_built(self.workspace, self.home, self.RUNNER))
        (self.workspace / 'build-universal').unlink()
        self.assertEqual(self.build()[:2], ('mode=incremental', True))

    def test_mark_built_never_crashes_on_a_malformed_state(self):
        self.build(finish=False)
        (self.workspace / 'build-universal').symlink_to(
            next(self.kept_tree().glob('*/DerivedData')), target_is_directory=True)
        for text in ('null', '[]', '{'):
            with self.subTest(text=text):
                next(self.kept_tree().glob(f'*/{state.INCREMENTAL_STATE}')).write_text(text)
                self.assertFalse(state.mark_built(self.workspace, self.home, self.RUNNER))

    def test_another_paths_derived_data_is_adopted_not_rebuilt(self):
        self.build()
        old = next(self.kept_tree().glob('*/DerivedData'))
        moved = old.parent.with_name('0' * 32)
        old.parent.rename(moved)
        self.assertEqual(self.build()[:2], ('mode=incremental', True))
        kept = sorted(path.parent.name for path in self.kept_tree().glob('*/DerivedData'))
        self.assertEqual(len(kept), 1)
        self.assertNotEqual(kept[0], moved.name)

    def test_a_workspace_that_is_not_a_git_checkout_builds_from_empty(self):
        subprocess.run(['rm', '-rf', str(self.workspace / '.git')], check=True)
        self.outputs.write_text('')
        self.assertTrue(state.prepare(self.workspace, self.home, self.RUNNER, 'nightly-next', 'Xcode 26.6'))
        derived = self.workspace / 'build-universal'
        self.assertFalse(derived.is_symlink())
        self.assertEqual([path.name for path in derived.iterdir()], ['CompilationCache.noindex'])
        self.assertEqual(self.outputs.read_text(), '')

    def test_only_the_dedicated_builder_keeps_derived_data(self):
        self.assertTrue(state.dedicated('cmux7s-mac-mini-nightly-next'))
        self.assertTrue(state.dedicated(self.RUNNER))
        for runner in ('cmux15-glaeda', 'cmux15-glaeda-2', 'blacksmith-12vcpu-macos-26-1'):
            with self.subTest(runner=runner):
                self.assertFalse(state.dedicated(runner))
        self.assertFalse(state.mark_built(self.workspace, self.home, 'cmux15-glaeda'))

    def test_every_nightly_only_runner_keeps_state_without_the_builder_label(self):
        # Runs 41586556429 and 41570134320: the picker could not read the runners (HTTP 403), so the build took
        # the plain nightly-only label, prepare chose no mode, and the job restored the compilation cache and
        # Swift packages from R2 (280-320 s) and compiled cold. No builder label is needed any more.
        nightly_only = 'cmux7s-mac-mini-glaeda-nightly-only-3'
        self.assertTrue(state.nightly_only(nightly_only))
        self.assertTrue(state.nightly_only('ultra2-glaeda-nightly-only-xl-1'))
        self.assertTrue(state.nightly_only('ultra1-glaeda-nightly-only-xl-3'))
        self.assertTrue(state.nightly_only('host72s-mac-mini-nightly-only-3'))
        self.assertTrue(state.nightly_only('ultra2-nightly-only-xl-1'))
        self.assertTrue(state.keeps_state('ultra2-glaeda-nightly-only-xl-1'))
        self.assertTrue(state.dedicated('ultra2-glaeda-nightly-only-xl-1'))
        self.assertFalse(state.nightly_only('cmux15-glaeda-nightly-only-'))
        self.assertFalse(state.nightly_only('ultra2-glaeda-nightly-only-xl-'))
        self.assertTrue(state.keeps_state(nightly_only))
        self.assertTrue(state.dedicated(nightly_only))
        self.assertFalse(state.dedicated('blacksmith-6vcpu-macos-26-x'))
        self.outputs.write_text('')
        self.assertTrue(state.prepare(self.workspace, self.home, nightly_only, 'nightly-next', 'Xcode 26.6'))
        self.assertIn('mode=clean', self.outputs.read_text())
        self.assertTrue((self.workspace / 'build-universal').is_symlink())
        self.assertTrue((self.workspace / '.spm-cache').is_symlink())
        # The build finished: the next build on this slot may be incremental.
        self.assertTrue(state.mark_built(self.workspace, self.home, nightly_only))
        self.outputs.write_text('')
        state.prepare(self.workspace, self.home, nightly_only, 'nightly-next', 'Xcode 26.6')
        self.assertIn('mode=incremental', self.outputs.read_text())
        # A workspace prepare never linked has nothing to mark.
        plain = Path(tempfile.mkdtemp())
        self.addCleanup(subprocess.run, ['rm', '-rf', str(plain)])
        self.assertFalse(state.mark_built(plain, self.home, nightly_only))

    def test_prepare_offers_the_host_build_root_to_a_plain_nightly_only_slot(self):
        """main() with no NIGHTLY_ONLY_BUILDER in the environment: a mode, and the Release build step may
        take the Mac's one build root (app-host-build-root.sh)."""
        github_env = self.root / 'env'
        github_env.write_text('')
        self.outputs.write_text('')
        environ = git_fixture_env.fixture_env({'RUNNER_NAME': 'cmux15-glaeda-nightly-only-2', 'GITHUB_ENV': str(github_env),
                   'GITHUB_WORKSPACE': str(self.workspace), 'HOME': str(self.home)})
        with mock.patch.dict(os.environ, environ), mock.patch.object(state, 'toolchain_identity',
                                                                   return_value='Xcode 26.6'):
            os.environ.pop('NIGHTLY_ONLY_BUILDER', None)
            self.assertEqual(state.main(['nightly_build_state.py', 'prepare', 'nightly-next']), 0)
        self.assertIn('mode=clean', self.outputs.read_text())
        self.assertIn('CMUX_NIGHTLY_HOST_BUILD_ROOT=1', github_env.read_text())
        self.assertIn('CMUX_NEXT_NOTICES_CACHE=', github_env.read_text())

    def test_prepare_offers_the_host_build_root_to_rc_xl_builder_slot(self):
        """RC builds routed to glaeda-nightly-only-xl-builder (ultra2-glaeda-nightly-only-xl-K)
        get warm kept state and the RC host build root instead of compiling cold."""
        github_env = self.root / 'env-rc'
        github_env.write_text('')
        self.outputs.write_text('')
        environ = git_fixture_env.fixture_env({'RUNNER_NAME': 'ultra2-glaeda-nightly-only-xl-3', 'GITHUB_ENV': str(github_env),
                   'GITHUB_WORKSPACE': str(self.workspace), 'HOME': str(self.home)})
        with mock.patch.dict(os.environ, environ), mock.patch.object(state, 'toolchain_identity',
                                                                   return_value='Xcode 27.2'):
            self.assertEqual(state.main(['nightly_build_state.py', 'prepare', 'rc']), 0)
        self.assertIn('mode=clean', self.outputs.read_text())
        self.assertIn('CMUX_NIGHTLY_HOST_BUILD_ROOT=1', github_env.read_text())
        self.assertIn('CMUX_NEXT_NOTICES_CACHE=', github_env.read_text())
        self.assertTrue((self.workspace / 'build-universal').is_symlink())
        self.assertIn('rc-ultra2-glaeda-nightly-only-xl-3', str((self.workspace / 'build-universal').resolve()))

    def test_notices_cache_keeps_origin_tag_stamps(self):
        """The notices' origin-tag stamps survive between jobs, so a warm nightly reads no github.com for a
        source tag it verified before (RFD 0265 drill, 2026-12-16); checkouts and stray files still go."""
        runner = 'rc-builder-nightly-only-2'
        cache = self.home / state.STATE_ROOT / state.state_key(runner) / state.NOTICES_CACHE
        (cache / 'origin-tags').mkdir(parents=True)
        (cache / 'origin-tags/cmux-rbh-src-e03f9bf4b4b').write_text('e03f9bf4b4b4753351864ca5bb97e1c5c0adf074\n')
        (cache / 'origin-tags/planted').mkdir()
        (cache / 'registry/src').mkdir(parents=True)
        (cache / 'cmux-src-0123').mkdir()
        (cache / 'cmux-src-0123/.cargo').mkdir()
        (cache / 'stray.txt').write_text('x')
        self.assertEqual(state.notices_cache(self.home, runner), cache)
        self.assertEqual((cache / 'origin-tags/cmux-rbh-src-e03f9bf4b4b').read_text(),
                         'e03f9bf4b4b4753351864ca5bb97e1c5c0adf074\n')
        self.assertFalse((cache / 'origin-tags/planted').exists())
        self.assertTrue((cache / 'registry/src').is_dir())
        self.assertFalse((cache / 'cmux-src-0123').exists())
        self.assertFalse((cache / 'stray.txt').exists())

    def test_kept_package_state_is_not_sanitized_away(self):
        """The warm builder skips the R2 package restore, so its kept workspace-state.json names this
        workspace; deleting it made xcodebuild re-fetch every package (up to 222 s, run 41439348303)."""
        workflow = nightly_source()
        job = workflow[workflow.index('\n  build-nightly-app:\n'):workflow.index('\n  build-nightly-remote-daemon:\n')]
        restore = job[job.index('      - name: Cache Swift packages\n'):]
        restore = restore[:restore.index('\n      - name:', 1)]
        sanitize = job[job.index('      - name: Sanitize Swift package cache\n'):]
        sanitize = sanitize[:sanitize.index('\n      - name:', 1)]
        self.assertIn("steps.release-derived-data.outputs.mode == ''", restore)
        self.assertIn("steps.release-derived-data.outputs.mode == ''", sanitize)


class FlaggedBuilder(DedicatedBuilder):
    """nightly-next-one's runner: a name nightly_only() refuses, warm by CMUX_NIGHTLY_KEEP_STATE=1 alone."""
    RUNNER = 'cmux15-xl-2'

    def setUp(self):
        super().setUp()
        saved = os.environ.get(state.KEEP_STATE_FLAG)
        os.environ[state.KEEP_STATE_FLAG] = '1'
        self.addCleanup(lambda: os.environ.pop(state.KEEP_STATE_FLAG, None) if saved is None
                        else os.environ.__setitem__(state.KEEP_STATE_FLAG, saved))

    # By runner name only; the flag keeps state on any name and never offers the host build root (below).
    test_only_the_dedicated_builder_keeps_derived_data = None
    test_prepare_offers_the_host_build_root_to_a_plain_nightly_only_slot = None
    test_prepare_offers_the_host_build_root_to_rc_xl_builder_slot = None

    def test_its_fallback_tree_never_prints_a_release_build_line(self):
        """Run 48480828372 printed "NEXT Release build: clean DerivedData (no earlier build on this builder)" for this
        per-runner tree beside the host build root's incremental build: only prepare-host names the Release build."""
        import contextlib
        import io
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.build()
        self.assertNotIn('NEXT Release build:', out.getvalue())
        self.assertIn('NEXT fallback DerivedData (used only when the host build root cannot be taken): clean', out.getvalue())

    def test_the_runner_name_alone_keeps_nothing(self):
        os.environ.pop(state.KEEP_STATE_FLAG)
        self.assertFalse(state.keeps_state(self.RUNNER))
        self.assertFalse(state.prepare(self.workspace, self.home, self.RUNNER, 'nightly-next', 'Xcode 26.6'))

    def test_its_kept_root_is_its_users_alone(self):
        self.build()
        for private in (self.home / state.STATE_ROOT, self.kept_tree()):
            self.assertEqual(private.stat().st_mode & 0o777, 0o700, private)

    def test_both_signing_runners_of_the_mac_build_on_one_tree(self):
        self.assertEqual(self.kept_tree().name, 'one-job')
        self.assertEqual(self.build()[:2], ('mode=clean', False))
        self.commit({'Sources/a.swift': 'let a = 2\n'})
        self.RUNNER = 'cmux15-glaeda-1'
        self.assertEqual(self.build()[:2], ('mode=incremental', True))

    def test_the_host_build_roots_derived_data_is_never_adopted_or_removed(self):
        # The one-Mac builder, 2026-12-10 (runs 48480828348, 48480828356): the slot's prepare took one-job/host/DerivedData for
        # another identity's, adopted it, and the host build root then built from empty every run.
        host = state.one_job_host_root(self.home) / 'DerivedData' / 'Build'
        host.mkdir(parents=True)
        (host / 'object.o').write_text('the host root keeps this')
        self.build()
        self.commit({'Sources/a.swift': 'let a = 3\n'})
        self.build()
        self.assertEqual((host / 'object.o').read_text(), 'the host root keeps this')
        self.assertNotIn('adopted', self.outputs.read_text())

    def test_a_live_holder_sends_a_second_job_to_a_cold_build(self):
        # Refused (this lease records no bound), the second job builds cold in its own workspace, never red, and
        # leaves the holder's lease alone (cmux-infra#3394).
        tree = self.kept_tree()
        tree.mkdir(parents=True)
        holder = {'tracking': 'other', 'run': '7', 'worker': 4242}
        (tree / state.ONE_JOB_LEASE).write_text(json.dumps(holder))
        with mock.patch.object(state, 'live_worker', return_value=True), \
                mock.patch('builtins.print') as printed:
            self.assertFalse(state.prepare(self.workspace, self.home, self.RUNNER, 'nightly-next', 'Xcode 26.6'))
        said = ' '.join(str(a) for c in printed.call_args_list for a in c.args)
        self.assertIn('held by run 7', said)
        self.assertIn('::warning', said)
        self.assertEqual(json.loads((tree / state.ONE_JOB_LEASE).read_text()), holder)
        with mock.patch.object(state, 'live_worker', return_value=False):
            self.assertTrue(state.prepare(self.workspace, self.home, self.RUNNER, 'nightly-next', 'Xcode 26.6'))

    def test_only_the_holder_releases_the_tree(self):
        with mock.patch.dict(os.environ, {'RUNNER_TRACKING_ID': 'mine'}):
            self.build()
            lease = self.kept_tree() / state.ONE_JOB_LEASE
            self.assertEqual(json.loads(lease.read_text())['tracking'], 'mine')
            with mock.patch.dict(os.environ, {'RUNNER_TRACKING_ID': 'other'}):
                self.assertFalse(state.release_lease(self.home))
            self.assertTrue(state.release_lease(self.home))
            self.assertEqual(lease.read_text(), '')

    def test_it_builds_from_one_fixed_source_path_not_the_workspace(self):
        env_file = self.root / 'github-env'
        env_file.write_text('')
        with mock.patch.dict(os.environ, {'GITHUB_ENV': str(env_file), 'GITHUB_WORKSPACE': str(self.workspace),
                                          'RUNNER_NAME': self.RUNNER}), \
                mock.patch.object(state.Path, 'home', return_value=self.home), \
                mock.patch.object(state, 'toolchain_identity', return_value='Xcode 26.6'):
            self.assertEqual(state.main(['nightly_build_state.py', 'prepare', 'nightly-next']), 0)
        written = dict(line.split('=', 1) for line in env_file.read_text().splitlines())
        host = self.home / 'Library/Caches/cmux-nightly-next/one-job/host'
        self.assertEqual(written['CMUX_NIGHTLY_HOST_BUILD_ROOT'], '1')
        self.assertEqual(written['CMUX_NIGHTLY_HOST_ROOT'], str(host))
        self.assertNotIn(str(self.workspace), written['CMUX_NIGHTLY_HOST_ROOT'])
        self.assertNotIn('/Users/Shared', written['CMUX_NIGHTLY_HOST_ROOT'])
        self.assertIn('CMUX_NEXT_NOTICES_CACHE=', env_file.read_text())
        # app-host-build-root.sh builds in $CMUX_NIGHTLY_HOST_ROOT/src into its DerivedData.
        script = (ROOT / 'scripts/ci/nightly-steps/app-host-build-root.sh').read_text()
        self.assertIn('root="${CMUX_NIGHTLY_HOST_ROOT:-', script)
        self.assertIn('build_root="$root/src"', script)
        self.assertIn('derived_data="$root/DerivedData"', script)


class HostBuildRoot(unittest.TestCase):
    """Both dedicated slots of a nightly Mac build in one root (app-host-build-root.sh), so the
    compilation cache keys and the kept DerivedData are the same whichever slot builds."""
    SCRIPTS = ('scripts/ci/nightly-steps/app-host-build-root.sh', 'scripts/ci/canonical-build-root.sh',
               'scripts/ci/apfs_clone.py', 'scripts/ci/sync_tree.py', 'scripts/cmux-next/host_build_lock.py',
               'scripts/ci/nightly_build_state.py', 'scripts/ci/ci_process_tree.py', 'scripts/ci/builder_products.py',
               'scripts/ci/host_headline.py')

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.origin = self.root / 'origin'
        self.origin.mkdir()
        self.git(self.origin, 'init', '-q')
        files = {name: (ROOT / name).read_text() for name in self.SCRIPTS}
        files.update({'Sources/a.swift': 'let a = 1\n', 'Package.resolved': '{}\n',
                      state.BUILD_WORKFLOW: DedicatedBuilder.WORKFLOW.format(flags='-DCMUX_A')})
        self.commit(files)
        for name in self.SCRIPTS:
            (self.origin / name).chmod((ROOT / name).stat().st_mode & 0o777)
        self.git(self.origin, 'add', '-A')
        self.git(self.origin, 'commit', '-qm', 'modes')
        self.home = self.root / 'home'
        self.host = self.root / 'host'
        self.slots = {}
        for slot in ('1', '2'):
            workspace = self.root / f'slot{slot}'
            subprocess.run(['git', 'clone', '-q', str(self.origin), str(workspace)], check=True)
            self.slots[slot] = workspace
        bin_dir = self.root / 'bin'
        bin_dir.mkdir()
        for tool, text in (('xcodebuild', 'echo Xcode 26.6'), ('xcrun', 'echo 25G5')):
            (bin_dir / tool).write_text(f'#!/bin/sh\n{text}\n')
            (bin_dir / tool).chmod(0o755)
        self.env = {**os.environ, 'PATH': f'{bin_dir}:{os.environ["PATH"]}', 'HOME': str(self.home),
                    'BUILD_TRACK': 'nightly-next', 'CMUX_NIGHTLY_HOST_BUILD_ROOT': '1',
                    'CMUX_NIGHTLY_HOST_ROOT': str(self.host), 'CMUX_NIGHTLY_DISK_USED_PERCENT': '50'}
        for name in ('GITHUB_ENV', 'GITHUB_OUTPUT', 'RUNNER_ENVIRONMENT', 'CMUX_CI_CANONICAL_ROOT', *state.BUILD_SETTINGS):
            self.env.pop(name, None)

    def git(self, repo, *args):
        return subprocess.run(['git', '-C', str(repo), '-c', 'user.name=t', '-c', 'user.email=t@t', *args],
                              check=True, capture_output=True, text=True).stdout

    def commit(self, files):
        for name, text in files.items():
            path = self.origin / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text)
        self.git(self.origin, 'add', '-A')
        self.git(self.origin, 'commit', '-qm', 'x')

    def build(self, slot, succeed=True, hold=None, status=None, flags=None):
        """One Release build step on SLOT: take the root, 'compile', hand the products over. A build that does not
        succeed records xcodebuild's STATUS as app-build-release.sh does (fail_host_build), or nothing. FLAGS, when
        given, are the xcodebuild settings app-build-release.sh holds before it takes the root; they are printed after."""
        workspace = self.slots[slot]
        self.git(workspace, 'pull', '-q', '--ff-only')
        # The earlier step linked the slot's own kept state (nightly_build_state.py prepare).
        slot_dd = self.home / 'Library/Caches/cmux-nightly-next' / f'runner-{slot}' / 'identity/DerivedData'
        slot_dd.mkdir(parents=True, exist_ok=True)
        # A slot that built in the host root before holds its own copy of the products (finish_host).
        state.remove(workspace / 'build-universal')
        (workspace / 'build-universal').symlink_to(slot_dd)
        packages = slot_dd.parent / 'SourcePackages/checkouts/pkg'
        packages.mkdir(parents=True, exist_ok=True)
        (workspace / '.spm-cache').unlink(missing_ok=True)
        (workspace / '.spm-cache').symlink_to(slot_dd.parent / 'SourcePackages')
        script = (
            'set -euo pipefail\n'
            + (f'notary_test_flags=({" ".join(shlex.quote(f) for f in flags)})\n' if flags is not None else '')
            + 'source scripts/ci/nightly-steps/app-host-build-root.sh\n'
            + ("printf 'flag=%s\\n' \"${notary_test_flags[@]}\"; echo \"cache=${host_root_compilation_cache:-YES}\"\n"
               if flags is not None else '')
            + 'echo "root=$host_root"\n'
            'kept=no; [[ -f "$derived_data/Build/Intermediates.noindex/a.o" ]] && kept=yes\n'
            'echo "kept=$kept"\n'
            'mkdir -p "$derived_data/Build/Intermediates.noindex" "$derived_data/Build/Products/Release/cmux.app"\n'
            'echo compiled > "$derived_data/Build/Intermediates.noindex/a.o"\n'
            'echo app > "$derived_data/Build/Products/Release/cmux.app/binary"\n'
            + ('[[ -z "$host_root" ]] || python3 scripts/ci/nightly_build_state.py finish-host "$host_root"\n' if succeed
               else f'[[ -z "$host_root" ]] || python3 scripts/ci/nightly_build_state.py fail-host "$host_root" {status}\n'
               if status is not None else '')
        )
        env = {**self.env, 'GITHUB_WORKSPACE': str(workspace), 'RUNNER_NAME': f'runner-{slot}'}
        if hold:
            env['CMUX_NIGHTLY_HOST_ROOT'] = str(hold)
        result = subprocess.run(['bash', '-c', script], cwd=workspace, env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=300)
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
        return result.stdout + result.stderr

    def test_both_slots_build_in_one_root_and_carry_its_derived_data(self):
        first = self.build('1')
        self.assertIn(f'root={self.host}', first)
        self.assertIn('NEXT Release build: clean', first)
        self.assertIn('kept=no', first)
        self.assertRegex(first, r'NEXT host product cleanup: mode=(clean|missing) bundle_candidates=0 elapsed_seconds=\d+\.\d{3}')
        self.assertRegex(first, r'NEXT host product handoff: method=(clone|copy)')
        # The workspace gets its own copy of the products; the slot's own DerivedData is gone.
        products = self.slots['1'] / 'build-universal/Build/Products/Release/cmux.app/binary'
        self.assertEqual(products.read_text(), 'app\n')
        self.assertFalse((self.slots['1'] / 'build-universal').is_symlink())
        self.assertFalse((self.home / 'Library/Caches/cmux-nightly-next/runner-1/identity/DerivedData').exists())
        self.assertTrue((self.host / 'src/.spm-cache').is_symlink())
        self.assertTrue((self.host / 'SourcePackages/checkouts/pkg').is_dir())

        # The other slot builds the next tip incrementally on the same DerivedData, although its own
        # checkout never held the commit the host built last.
        self.commit({'Sources/a.swift': 'let a = 2\n'})
        second = self.build('2')
        self.assertIn('NEXT Release build: incremental', second)
        self.assertIn('kept=yes', second)
        self.assertRegex(second, r'NEXT host product cleanup: mode=incremental bundle_candidates=1 elapsed_seconds=\d+\.\d{3}')
        self.assertRegex(second, r'NEXT host product handoff: method=(clone|copy)')

    def test_the_host_root_has_swift_compare_file_contents_not_times(self):
        """Each slot's checkout has its own file times and swift-driver compares times: every nightly compiled every
        Swift file on a kept DerivedData (runs 49876653763 and 49880672575, 504-536 s). The host root's build hashes
        contents, in the one OTHER_SWIFT_FLAGS, and builds without the compilation cache, whose replays the driver
        never records as built. A slot in its own tree keeps the cache."""
        out = self.build('1', flags=['OTHER_SWIFT_FLAGS=$(inherited) -DCMUX_A', 'build'])
        self.assertIn('flag=OTHER_SWIFT_FLAGS=$(inherited) -DCMUX_A -enable-incremental-file-hashing\nflag=build\ncache=NO\n', out)
        self.commit({'Sources/a.swift': 'let a = 2\n'})
        out = self.build('2', flags=['build'])
        self.assertIn('flag=OTHER_SWIFT_FLAGS=$(inherited) -enable-incremental-file-hashing\nflag=build\ncache=NO\n', out)
        # A slot that cannot take the root builds in its own tree with its settings as they were.
        busy = self.root / 'busy'
        busy.mkdir()
        (busy / 'lock').write_text('')
        with open(busy / 'lock') as held:
            fcntl.flock(held, fcntl.LOCK_EX)
            out = self.build('1', flags=['build'], hold=busy)
        self.assertIn('flag=build\n', out)
        self.assertNotIn('file-hashing', out)
        self.assertIn('cache=YES\n', out)

    def test_the_host_root_keeps_unchanged_files_times_across_slots(self):
        """Each slot's checkout gives every file its own time. A host root cloned from it looked entirely edited to
        clang and to swift-driver's explicit-module planning, so every incremental nightly rebuilt the C modules and
        planned every Swift module again. The kept tree keeps an unchanged file's time; a changed file is newer than
        any earlier build."""
        self.build('1')
        unchanged = self.host / 'src/Package.resolved'
        edited = self.host / 'src/Sources/a.swift'
        os.utime(unchanged, ns=(1_600_000_000_000_000_000, 1_600_000_000_000_000_000))
        os.utime(edited, ns=(1_600_000_000_000_000_000, 1_600_000_000_000_000_000))
        inode = unchanged.stat().st_ino
        self.commit({'Sources/a.swift': 'let a = 2\n'})
        # The other slot's checkout carries a time of its own, older than the host's last build, for the edit too.
        self.git(self.slots['2'], 'pull', '-q', '--ff-only')
        for name in ('Package.resolved', 'Sources/a.swift'):
            os.utime(self.slots['2'] / name, ns=(1_500_000_000_000_000_000, 1_500_000_000_000_000_000))
        before = time.time_ns()
        out = self.build('2')
        self.assertIn('identical kept with their times', out)
        self.assertEqual(unchanged.stat().st_mtime_ns, 1_600_000_000_000_000_000)
        self.assertEqual(unchanged.stat().st_ino, inode)
        self.assertEqual(edited.read_text(), 'let a = 2\n')
        self.assertGreaterEqual(edited.stat().st_mtime_ns, before - 2_000_000_000)
        self.assertIn('kept=yes', out)

    def test_the_host_root_excludes_background_rust_target_and_node_modules(self):
        self.build('1')
        unchanged = self.host / 'src/Package.resolved'
        os.utime(unchanged, ns=(1_600_000_000_000_000_000, 1_600_000_000_000_000_000))
        inode = unchanged.stat().st_ino
        rcgu = self.slots['2'] / 'cmux-tui/target/client-app/release/deps/cmux.rcgu.o'
        rcgu.parent.mkdir(parents=True, exist_ok=True)
        rcgu.write_text('obj')
        nm = self.slots['2'] / 'webviews/node_modules/pkg/index.js'
        nm.parent.mkdir(parents=True, exist_ok=True)
        nm.write_text('js')
        out = self.build('2')
        self.assertNotIn('in-place sync failed', out)
        self.assertIn('identical kept with their times', out)
        self.assertEqual(unchanged.stat().st_mtime_ns, 1_600_000_000_000_000_000)
        self.assertEqual(unchanged.stat().st_ino, inode)
        self.assertFalse((self.host / 'src/cmux-tui/target').exists())
        self.assertFalse((self.host / 'src/webviews/node_modules').exists())

    def test_a_structure_change_since_the_hosts_last_build_builds_on_it(self):
        self.build('1')
        self.commit({'cmux.xcodeproj/project.pbxproj': '// targets\n'})
        out = self.build('2')
        self.assertIn('NEXT Release build: incremental DerivedData (1 since the last clean build; cmux.xcodeproj/project.pbxproj changed: '
                      'Xcode rebuilds what it reaches)', out)
        self.assertIn('kept=yes', out)

    def test_an_unfinished_host_build_still_builds_on_it(self):
        self.build('1', succeed=False)
        self.commit({'Sources/a.swift': 'let a = 3\n'})
        out = self.build('2')
        self.assertIn('NEXT Release build: incremental', out)
        self.assertIn('kept=yes', out)

    def test_a_compile_error_lets_the_next_build_build_on_what_it_finished(self):
        """Run 43371038867 failed on a Swift error on the signing Mac (xcodebuild status 65), and the next nightly-next-one,
        43390156751, compiled clean for 438 s ("the last build did not finish"). xcodebuild records only the
        tasks it finished, so the next build reuses them and compiles the rest."""
        self.build('1', succeed=False, status=65)
        self.commit({'Sources/a.swift': 'let a = 3\n'})
        out = self.build('2')
        self.assertIn('NEXT Release build: incremental DerivedData (1 since the last clean build, on a failed build)', out)
        self.assertIn('kept=yes', out)
        # Its success makes the next one an ordinary incremental build.
        self.commit({'Sources/a.swift': 'let a = 4\n'})
        self.assertIn('NEXT Release build: incremental DerivedData (2 since the last clean build)', self.build('1'))

    def test_a_build_service_crash_drops_only_the_build_database(self):
        """A crashed Xcode build service leaves at most its build database unreadable: that goes, the objects, the module
        caches and the CAS stay (the 2026-11-27 crashes came from a 95-97% full volume, which prune_reason covers)."""
        self.build('1')
        (self.host / 'CompilationCache/blob').write_text('cas')
        database = self.host / 'DerivedData' / state.BUILD_DATABASE[0]
        database.mkdir(parents=True)
        (database / 'build.db').write_text('db')
        (self.host / state.HOST_CRASH_MARK).write_text('')
        self.commit({'Sources/a.swift': 'let a = 3\n'})
        out = self.build('2')
        self.assertIn('the Xcode build service crashed in the last build; removed only its build database', out)
        self.assertIn('NEXT Release build: incremental', out)
        self.assertIn('kept=yes', out)
        self.assertTrue((self.host / 'CompilationCache/blob').exists())
        self.assertFalse(database.exists())
        self.assertFalse((self.host / state.HOST_CRASH_MARK).exists())

    def test_a_full_data_volume_drops_the_cas_and_keeps_derived_data(self):
        """A nearly full volume drops the compilation cache and builds incrementally on the kept DerivedData: a clean
        build writes the same DerivedData back, so emptying it made no room (the one-Mac builder, 2026-12-10: 10 clean
        builds in a day on this rule, 3.7 GiB freed each). Leo, 2026-12-10: "aim for 0 full rebuilds"."""
        self.build('1')
        (self.host / 'CompilationCache/blob').write_text('cas')
        self.env['CMUX_NIGHTLY_DISK_USED_PERCENT'] = '97'
        self.env['CMUX_NIGHTLY_DISK_FREE_GIB'] = '30'
        self.commit({'Sources/a.swift': 'let a = 3\n'})
        out = self.build('2')
        self.assertIn('NEXT host build root pruned: the data volume is 97% used (over 90%) with 30 GiB free', out)
        self.assertIn('after evicting every idle cache this script owns', out)
        self.assertIn('kept DerivedData', out)
        self.assertIn('NEXT Release build: incremental', out)
        self.assertNotIn('NEXT Release build: clean', out)
        self.assertIn('kept=yes', out)
        self.assertFalse((self.host / 'CompilationCache/blob').exists())

    def test_idle_identity_trees_go_before_the_host_cas(self):
        """A retired source path's identity tree (compilation cache, package checkouts) idle past IDENTITY_IDLE_HOURS
        goes at the next host build, logged, before the host root's own cache; a recent one and the host root stay."""
        self.build('1')
        state_root = self.host.parent
        idle = state_root / ('a' * 32)
        recent = state_root / ('b' * 32)
        for tree in (idle, recent):
            (tree / 'CompilationCache').mkdir(parents=True)
            (tree / 'CompilationCache/blob').write_text('cas')
        old = time.time() - 20 * 3600
        for path in (idle, idle / 'CompilationCache'):
            os.utime(path, (old, old))
        (self.host / 'CompilationCache/blob').write_text('cas')
        self.commit({'Sources/a.swift': 'let a = 3\n'})
        out = self.build('2')
        self.assertIn(f'NEXT build cache evicted: {idle} (', out)
        self.assertIn('no build for 20 h (over 12)', out)
        self.assertFalse(idle.exists())
        self.assertTrue(recent.exists())
        self.assertTrue((self.host / 'CompilationCache/blob').exists())
        self.assertIn('swift-build: incremental reason=', out)

    def test_a_full_share_with_room_left_keeps_the_cas_and_derived_data(self):
        """A big shared volume over 90% with room for builds left builds incrementally: the prune would free only
        what the next build writes back, and cost a clean build."""
        self.build('1')
        (self.host / 'CompilationCache/blob').write_text('cas')
        self.env['CMUX_NIGHTLY_DISK_USED_PERCENT'] = '95'
        self.env['CMUX_NIGHTLY_DISK_FREE_GIB'] = '47'
        self.commit({'Sources/a.swift': 'let a = 3\n'})
        out = self.build('2')
        self.assertIn('NEXT host build root kept: the data volume is 95% used but 47 GiB is free', out)
        self.assertNotIn('NEXT host build root pruned', out)
        self.assertIn('NEXT Release build: incremental', out)
        self.assertIn('kept=yes', out)
        self.assertTrue((self.host / 'CompilationCache/blob').exists())

    def test_two_failed_builds_in_a_row_still_build_on_it(self):
        self.build('1', succeed=False, status=65)
        self.commit({'Sources/a.swift': 'let a = 3\n'})
        self.build('2', succeed=False, status=65)
        self.commit({'Sources/a.swift': 'let a = 4\n'})
        out = self.build('1')
        self.assertIn('NEXT Release build: incremental', out)
        self.assertIn('kept=yes', out)

    def test_a_killed_or_wrapper_failed_build_still_builds_on_it(self):
        for status in (143, 137, 1, 'x'):
            with self.subTest(status=status):
                self.build('1', succeed=False, status=status)
                self.commit({'Sources/a.swift': f'let a = "{status}"\n'})
                self.assertIn('kept=yes', self.build('2'))

    def test_an_import_or_package_change_after_a_failed_build_builds_on_it(self):
        self.build('1', succeed=False, status=65)
        self.commit({'Sources/a.swift': 'import Foundation\nlet a = 3\n'})
        self.assertIn('kept=yes', self.build('2'))
        self.build('1', succeed=False, status=65)
        self.commit({'Package.swift': '// targets\n'})
        self.assertIn('kept=yes', self.build('2'))

    def test_a_failure_after_a_finished_build_changes_nothing(self):
        self.build('1')
        python = subprocess.run(['python3', str(ROOT / 'scripts/ci/nightly_build_state.py'), 'fail-host', str(self.host), '65'],
                                env={**self.env, 'GITHUB_WORKSPACE': str(self.slots['1'])}, capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=300)
        self.assertEqual(python.returncode, 0, python.stderr)
        self.assertNotIn('failed', json.loads((self.host / state.HOST_STATE).read_text()))

    def test_the_release_build_records_every_xcodebuild_failure(self):
        """Both ways the Release step ends red after xcodebuild (the first build, or the one retry) record the status."""
        text = (ROOT / 'scripts/ci/nightly-steps/app-build-release.sh').read_text()
        self.assertIn('[[ "$retry_status" -eq 0 ]] || { fail_host_build "$retry_status"; exit "$retry_status"; }', text)
        self.assertIn('  fail_host_build "$release_status"\n  exit "$release_status"\n', text)
        exits = [line.strip() for line in text.splitlines() if re.search(r'\bexit "\$(release|retry)_status"', line)]
        self.assertEqual(len(exits), 2, exits)

    def test_a_held_root_builds_in_the_slots_own_tree(self):
        self.host.mkdir()
        holder = subprocess.Popen(['python3', '-c', 'import fcntl,sys,time\n'
                                   f'f=open({str(self.host / "lock")!r},"a");fcntl.flock(f,fcntl.LOCK_EX);'
                                   'print("held",flush=True);time.sleep(60)'], stdout=subprocess.PIPE, text=True, stdin=subprocess.DEVNULL)
        self.addCleanup(holder.wait)
        self.addCleanup(holder.kill)
        self.addCleanup(holder.stdout.close)
        self.assertEqual(holder.stdout.readline().strip(), 'held')
        out = self.build('1')
        self.assertIn('root=\n', out)
        self.assertTrue((self.slots['1'] / 'build-universal').is_symlink())

    def test_the_job_summary_says_the_host_roots_decision(self):
        """The slot's own prepare line always read "no earlier build on this builder" after a host-root
        build (runs 42033609306, 42018687632), though the host root decided; the summary names that one."""
        summary = self.root / 'summary.md'
        self.env['GITHUB_STEP_SUMMARY'] = str(summary)
        self.build('1')
        self.assertIn('- DerivedData: clean (no earlier build on this builder), host build root', summary.read_text())
        self.commit({'Sources/a.swift': 'let a = 2\n'})
        self.build('2')
        self.assertIn('- DerivedData: incremental (1 since the last clean build), host build root', summary.read_text())

    def test_the_release_summary_reports_cache_hits_and_the_fallback(self):
        log = self.root / 'build.log'
        log.write_text('note: 311 hits / 391 cacheable tasks (80%)\nnote: 435 hits / 517 cacheable tasks (84%)\n')
        summary = self.root / 'summary.md'
        env = {**self.env, 'GITHUB_STEP_SUMMARY': str(summary)}
        script = ROOT / 'scripts/ci/nightly-steps/release-build-summary.sh'
        # The cache the build really used: fleet-compilation-cache.sh stays local when the fleet socket is
        # missing or decide asked for a cold cache, and the retry runs local after the fleet cache failed.
        for cache, said in (('fleet', 'fleet cache'),
                            ('unavailable', 'local cache (the fleet cache was unavailable)'),
                            ('cold', 'local cache (a cold-cache run)'),
                            ('fallback', 'local cache after the fleet cache failed')):
            summary.write_text('')
            subprocess.run(['bash', str(script), str(log), cache], env=env, check=True, stdin=subprocess.DEVNULL, timeout=300)
            text = summary.read_text()
            self.assertIn('- compile cache: 435 hits / 517 cacheable tasks (84%), 82 missed', text)
            self.assertIn(f'- cache: {said}', text)
        # Xcode 26.6's compact line for a build with no hits (tests/test_build_metrics.py XCODE_26_6_COMPACT).
        log.write_text('note: 0/316 cacheable tasks\n')
        summary.write_text('')
        subprocess.run(['bash', str(script), str(log), 'fleet'], env=env, check=True, stdin=subprocess.DEVNULL, timeout=300)
        self.assertIn('- compile cache: 0 hits / 316 cacheable tasks (0%), 316 missed', summary.read_text())

    def test_the_release_build_never_depends_on_the_summary_helper(self):
        """The summary never fails the build, so its absence must not either: every harness that runs the Release
        step (tests/test_nightly_next_arm64_only.py and others) copies only the helpers it knows about."""
        text = (ROOT / 'scripts/ci/nightly-steps/app-build-release.sh').read_text()
        runs = [line.strip() for line in text.splitlines()
                if 'bash ' in line and 'release-build-summary.sh' in line and not line.lstrip().startswith('#')]
        self.assertEqual(runs, ['[[ -f scripts/ci/nightly-steps/release-build-summary.sh ]] '
                                '&& bash scripts/ci/nightly-steps/release-build-summary.sh "$@" || true'])

    def test_off_unless_the_slot_keeps_build_state(self):
        self.env['CMUX_NIGHTLY_HOST_BUILD_ROOT'] = ''
        self.assertIn('root=\n', self.build('1'))
        self.assertFalse(self.host.exists())

    def test_rc_track_uses_isolated_derived_data_and_seeds_packages_from_nightly_next(self):
        """RC keeps its own incremental DerivedData (different ARCHS/defines/icon from nightly-next) while sharing
        the notices crate cache, seeding SourcePackages from nightly-next, and sharing the R2 compilation cache key."""
        nightly_only = 'test-mac-mini-glaeda-nightly-only-6'
        self.assertTrue(state.prepare(self.slots['1'], self.home, nightly_only, 'rc', 'Xcode 26.6'))
        derived = self.slots['1'] / 'build-universal'
        self.assertTrue(derived.is_symlink())
        self.assertIn(f'rc-{nightly_only}', str(derived.resolve()))
        self.assertTrue(state.mark_built(self.slots['1'], self.home, nightly_only))

        # Host root SourcePackages for rc seeds from sibling nightly-next/SourcePackages when workspace .spm-cache is empty.
        fleet_root = self.root / 'fleet-xcode'
        nn_pkg = fleet_root / 'nightly-next' / 'SourcePackages'
        (nn_pkg / 'checkouts/pkg').mkdir(parents=True)
        (nn_pkg / 'checkouts/pkg/source.swift').write_text('seeded from nightly-next')
        (nn_pkg / 'workspace-state.json').write_text('{"stale": true}')
        rc_root = fleet_root / 'rc'
        rc_root.mkdir(parents=True)
        empty_ws = self.root / 'empty-rc-ws'
        empty_ws.mkdir()
        state.seed_packages(rc_root / 'SourcePackages', empty_ws)
        self.assertEqual((rc_root / 'SourcePackages/checkouts/pkg/source.swift').read_text(), 'seeded from nightly-next')
        self.assertFalse((rc_root / 'SourcePackages/workspace-state.json').exists())

        # Compilation cache key matches between nightly-next and rc on owned minis.
        fake_bin = self.root / 'fake-bin'
        fake_bin.mkdir()
        (fake_bin / 'xcodebuild').write_text('#!/bin/sh\necho "Xcode 26.6"\n')
        (fake_bin / 'xcodebuild').chmod(0o755)
        keys = {}
        for track in ('nightly-next', 'rc'):
            out_file = self.root / f'out-{track}.txt'
            out_file.write_text('')
            env = {'PATH': f'{fake_bin}:{os.environ.get("PATH", "/usr/bin:/bin")}',
                   'RUNNER_NAME': 'cmux7s-glaeda-1', 'GITHUB_WORKSPACE': '/w/cmux',
                   'CACHE_KEY_TRACK': track, 'GITHUB_OUTPUT': str(out_file)}
            subprocess.run(['bash', str(ROOT / 'scripts/ci/nightly-steps/app-compilation-cache-key.sh')],
                           env=env, check=True, stdin=subprocess.DEVNULL, timeout=30)
            keys[track] = out_file.read_text().strip()
        self.assertEqual(keys['nightly-next'], keys['rc'])

    def test_bidirectional_cross_channel_apfs_clonefile_seeding(self):
        """nightly-next <-> rc <-> release bidirectionally APFS-clone SourcePackages, CompilationCache, and DerivedData
        with stale .app and XCBuildData stripped and full write isolation."""
        fleet_root = self.root / 'fleet-xcode-bidir'
        nn_root = fleet_root / 'nightly-next'
        rc_root = fleet_root / 'rc'
        (nn_root / 'SourcePackages' / 'checkouts' / 'pkg').mkdir(parents=True)
        (nn_root / 'SourcePackages' / 'checkouts' / 'pkg' / 'a.swift').write_text('pkg-from-nn')
        (nn_root / 'SourcePackages' / 'workspace-state.json').write_text('{"stale": true}')
        (nn_root / 'CompilationCache' / 'v1').mkdir(parents=True)
        (nn_root / 'CompilationCache' / 'v1' / 'cas.bin').write_bytes(b'cas-nn')
        (nn_root / 'DerivedData' / 'Build' / 'Intermediates.noindex' / 'XCBuildData').mkdir(parents=True)
        (nn_root / 'DerivedData' / 'Build' / 'Intermediates.noindex' / 'XCBuildData' / 'build.db').write_text('stale')
        (nn_root / 'DerivedData' / 'Build' / 'Intermediates.noindex' / 'App.build').mkdir(parents=True)
        (nn_root / 'DerivedData' / 'Build' / 'Intermediates.noindex' / 'App.build' / 'main.o').write_bytes(b'obj-nn')
        (nn_root / 'DerivedData' / 'Build' / 'Products' / 'Release' / 'cmux.app').mkdir(parents=True)
        (nn_root / 'DerivedData' / 'Build' / 'Products' / 'Release' / 'cmux.app' / 'Info.plist').write_text('nn')
        (rc_root / 'src').mkdir(parents=True)
        # Initialize minimal git repo in rc_root/src
        subprocess.run(['git', 'init', '-q'], cwd=rc_root / 'src', check=True)
        subprocess.run(['git', 'config', 'user.email', 'ci@example.com'], cwd=rc_root / 'src', check=True)
        subprocess.run(['git', 'config', 'user.name', 'CI'], cwd=rc_root / 'src', check=True)
        (rc_root / 'src' / 'README.md').write_text('hi')
        subprocess.run(['git', 'add', 'README.md'], cwd=rc_root / 'src', check=True)
        subprocess.run(['git', 'commit', '-q', '-m', 'init'], cwd=rc_root / 'src', check=True)
        empty_ws = self.root / 'empty-bidir-ws'
        empty_ws.mkdir()

        # 1. Forward: nightly-next -> rc (real macOS APFS clonefile when on darwin)
        clone_patch = (mock.patch.object(state, '_apfs_clone_tree', side_effect=lambda s, d: (shutil.copytree(s, d, symlinks=True), True)[1]) if sys.platform != 'darwin' else mock.patch.object(state, 'prune_reason', return_value=''))
        with clone_patch, mock.patch.object(state, 'prune_reason', return_value=''), mock.patch.object(state, 'input_key', return_value='k1'):
            mode, why = state.prepare_host(rc_root, empty_ws, 'Xcode 27.2')
        if True:
            self.assertEqual(mode, 'incremental')
            self.assertIn('seeded DerivedData from nightly-next', why)
            self.assertEqual((rc_root / 'CompilationCache' / 'v1' / 'cas.bin').read_bytes(), b'cas-nn')
            self.assertEqual((rc_root / 'DerivedData' / 'Build' / 'Intermediates.noindex' / 'App.build' / 'main.o').read_bytes(), b'obj-nn')
            self.assertFalse((rc_root / 'DerivedData' / 'Build' / 'Products' / 'Release' / 'cmux.app').exists())
            self.assertFalse((rc_root / 'DerivedData' / 'Build' / 'Intermediates.noindex' / 'XCBuildData').exists())
            # Donor intact & write-isolated
            (rc_root / 'DerivedData' / 'Build' / 'Intermediates.noindex' / 'App.build' / 'main.o').write_bytes(b'obj-rc')
            self.assertEqual((nn_root / 'DerivedData' / 'Build' / 'Intermediates.noindex' / 'App.build' / 'main.o').read_bytes(), b'obj-nn')
            self.assertTrue((nn_root / 'DerivedData' / 'Build' / 'Products' / 'Release' / 'cmux.app' / 'Info.plist').is_file())

            # 2. Reverse: rc -> fresh release host root (and rc -> fresh nightly-next!)
            rel_root = fleet_root / 'release'
            (rel_root / 'src').mkdir(parents=True)
            subprocess.run(['git', 'init', '-q'], cwd=rel_root / 'src', check=True)
            subprocess.run(['git', 'config', 'user.email', 'ci@example.com'], cwd=rel_root / 'src', check=True)
            subprocess.run(['git', 'config', 'user.name', 'CI'], cwd=rel_root / 'src', check=True)
            (rel_root / 'src' / 'README.md').write_text('hi')
            subprocess.run(['git', 'add', 'README.md'], cwd=rel_root / 'src', check=True)
            subprocess.run(['git', 'commit', '-q', '-m', 'init'], cwd=rel_root / 'src', check=True)
            with clone_patch, mock.patch.object(state, 'prune_reason', return_value=''), mock.patch.object(state, 'input_key', return_value='k2'):
                mode_rel, why_rel = state.prepare_host(rel_root, empty_ws, 'Xcode 27.2')
            self.assertEqual(mode_rel, 'incremental')
            self.assertIn('seeded DerivedData from rc', why_rel)
            self.assertEqual((rel_root / 'DerivedData' / 'Build' / 'Intermediates.noindex' / 'App.build' / 'main.o').read_bytes(), b'obj-rc')
            self.assertEqual((rel_root / 'SourcePackages' / 'checkouts' / 'pkg' / 'a.swift').read_text(), 'pkg-from-nn')


class CrossTierHostSeeding(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)

    def test_rc_shared_host_root_seeds_from_one_job_host_root_and_respects_lock(self):
        """RC builds in /Users/Shared/.../xcode/rc while nightly-next-build/prebuild keep warm state in
        $HOME/Library/Caches/cmux-nightly-next/one-job/host: cross-tier APFS seeding must bridge them,
        and skip any sibling whose lock is currently held by a live compile."""
        import fcntl, shutil
        fake_home = self.root / "cross-tier-home"
        one_job_host = fake_home / state.STATE_ROOT / state.ONE_JOB_STATE / state.HOST_ROOT_NAME
        (one_job_host / "SourcePackages" / "checkouts" / "pkg").mkdir(parents=True)
        (one_job_host / "SourcePackages" / "checkouts" / "pkg" / "a.swift").write_text("pkg-from-one-job")
        (one_job_host / "CompilationCache" / "v1").mkdir(parents=True)
        (one_job_host / "CompilationCache" / "v1" / "cas.bin").write_bytes(b"cas-one-job")
        (one_job_host / "DerivedData" / "Build" / "Intermediates.noindex" / "XCBuildData").mkdir(parents=True)
        (one_job_host / "DerivedData" / "Build" / "Intermediates.noindex" / "XCBuildData" / "build.db").write_text("stale")
        (one_job_host / "DerivedData" / "Build" / "Intermediates.noindex" / "App.build").mkdir(parents=True)
        (one_job_host / "DerivedData" / "Build" / "Intermediates.noindex" / "App.build" / "main.o").write_bytes(b"obj-one-job")
        (one_job_host / "DerivedData" / "Build" / "Products" / "Release" / "cmux.app").mkdir(parents=True)
        (one_job_host / "DerivedData" / "Build" / "Products" / "Release" / "cmux.app" / "Info.plist").write_text("nn")
        lock_file = one_job_host / "lock"
        lock_file.write_text("")

        def make_rc_root(name: str) -> Path:
            rc_root = self.root / name / "rc"
            (rc_root / "src").mkdir(parents=True)
            subprocess.run(["git", "init", "-q"], cwd=rc_root / "src", check=True)
            subprocess.run(["git", "config", "user.email", "ci@example.com"], cwd=rc_root / "src", check=True)
            subprocess.run(["git", "config", "user.name", "CI"], cwd=rc_root / "src", check=True)
            (rc_root / "src" / "README.md").write_text("hi")
            subprocess.run(["git", "add", "README.md"], cwd=rc_root / "src", check=True)
            subprocess.run(["git", "commit", "-q", "-m", "init"], cwd=rc_root / "src", check=True)
            return rc_root

        empty_ws = self.root / "empty-cross-tier-ws"
        empty_ws.mkdir()
        clone_patch = (
            mock.patch.object(state, "_apfs_clone_tree", side_effect=lambda s, d: (shutil.copytree(s, d, symlinks=True), True)[1])
            if sys.platform != "darwin"
            else mock.patch.object(state, "prune_reason", return_value="")
        )

        # 1. When one-job/host lock is held by a live compile, RC skips it without blocking.
        rc_locked = make_rc_root("shared-locked")
        with open(lock_file, "r+", encoding="utf-8") as fh:
            fcntl.flock(fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
            try:
                with mock.patch.dict(os.environ, {"HOME": str(fake_home)}),                      clone_patch, mock.patch.object(state, "prune_reason", return_value=""),                      mock.patch.object(state, "input_key", return_value="k-locked"):
                    mode_locked, why_locked = state.prepare_host(rc_locked, empty_ws, "Xcode 27.2")
            finally:
                fcntl.flock(fh, fcntl.LOCK_UN)
        self.assertEqual(mode_locked, "clean")
        self.assertIn("no earlier build on this builder", why_locked)

        # 2. When one-job/host is quiescent, RC seeds DerivedData, CompilationCache, and SourcePackages from it.
        rc_seeded = make_rc_root("shared-seeded")
        with mock.patch.dict(os.environ, {"HOME": str(fake_home)}),              clone_patch, mock.patch.object(state, "prune_reason", return_value=""),              mock.patch.object(state, "input_key", return_value="k-seeded"):
            mode, why = state.prepare_host(rc_seeded, empty_ws, "Xcode 27.2")
        self.assertEqual(mode, "incremental", f"expected seeded RC build from one-job/host, got {mode}: {why}")
        self.assertIn("seeded DerivedData from one-job", why)
        self.assertEqual((rc_seeded / "DerivedData" / "Build" / "Intermediates.noindex" / "App.build" / "main.o").read_bytes(), b"obj-one-job")
        self.assertEqual((rc_seeded / "CompilationCache" / "v1" / "cas.bin").read_bytes(), b"cas-one-job")
        self.assertEqual((rc_seeded / "SourcePackages" / "checkouts" / "pkg" / "a.swift").read_text(), "pkg-from-one-job")
        self.assertFalse((rc_seeded / "DerivedData" / "Build" / "Products" / "Release" / "cmux.app").exists())
        self.assertFalse((rc_seeded / "DerivedData" / "Build" / "Intermediates.noindex" / "XCBuildData").exists())


    def test_concurrent_compilation_cache_and_packages_share_quiescent_donor_lock(self):
        """Regression for Wave 149: seed_compilation_cache and seed_packages run concurrently in prepare_host
        and must both acquire LOCK_SH on the same quiescent donor lock without self-contending, while still
        skipping an active LOCK_EX donor."""
        import fcntl
        import threading

        donor = self.root / "nightly-next"
        (donor / "CompilationCache" / "v1").mkdir(parents=True)
        (donor / "CompilationCache" / "v1" / "cas.bin").write_bytes(b"cas-shared")
        (donor / "SourcePackages" / "checkouts" / "pkg").mkdir(parents=True)
        (donor / "SourcePackages" / "checkouts" / "pkg" / "a.swift").write_text("pkg-shared")
        lock_file = donor / "lock"
        lock_file.write_text("holder")

        empty_ws = self.root / "ws-concurrent"
        empty_ws.mkdir()
        rc = self.root / "rc"
        (rc / "src").mkdir(parents=True)

        barrier = threading.Barrier(2, timeout=5.0)

        def barrier_clone(src: Path, dst: Path) -> bool:
            barrier.wait()
            shutil.copytree(src, dst, symlinks=True)
            return True

        # Active LOCK_EX donor must still be refused by _sibling_lock_handle.
        with open(lock_file, "r+", encoding="utf-8") as exclusive:
            fcntl.flock(exclusive, fcntl.LOCK_EX | fcntl.LOCK_NB)
            try:
                self.assertIsNone(state._sibling_lock_handle(donor))
            finally:
                fcntl.flock(exclusive, fcntl.LOCK_UN)

        # Quiescent donor: both threads hold LOCK_SH simultaneously through the barrier and seed both trees.
        with mock.patch.object(state, "_apfs_clone_tree", side_effect=barrier_clone), \
                mock.patch.object(state, "prune_reason", return_value=""), \
                mock.patch.object(state, "input_key", return_value="k-conc"), \
                mock.patch.object(state, "seed_derived_data", return_value=""), \
                mock.patch.object(state, "git", return_value="a" * 40 + "\n"):
            state.prepare_host(rc, empty_ws, "Xcode 27.2")
        self.assertEqual((rc / "CompilationCache" / "v1" / "cas.bin").read_bytes(), b"cas-shared")
        self.assertEqual((rc / "SourcePackages" / "checkouts" / "pkg" / "a.swift").read_text(), "pkg-shared")


class EarlyOneJobRelease(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.home = self.root / 'home'
        self.ws = self.root / 'ws'
        self.ws.mkdir()
        self.host = self.root / 'host'
        self.host.mkdir()

    def test_release_after_build_frees_one_job_when_detached_and_keeps_when_symlinked(self):
        """After finish_host clones Products into a real workspace build-universal dir, release-after-build
        frees the one-job (or one-job-overlap) lease before pack/upload. Fallback symlink builds keep it."""
        ws = self.ws
        for tree_name in (state.ONE_JOB_STATE, state.OVERLAP_STATE):
            tree = self.home / state.STATE_ROOT / tree_name
            tree.mkdir(parents=True, exist_ok=True)
            lease_path = tree / state.ONE_JOB_LEASE
            lease_path.write_text(json.dumps({'tracking': 'track-1', 'run': '101', 'worker': 12345}))
            env = {
                'CMUX_NIGHTLY_KEEP_STATE': '1',
                'RUNNER_TRACKING_ID': 'track-1',
                'GITHUB_JOB': 'nightly-next-build',
                'CMUX_NIGHTLY_HOST_ROOT': str(tree / state.HOST_ROOT_NAME),
            }
            with mock.patch.dict(os.environ, env, clear=False):
                # Symlinked build-universal (fallback build): lease must stay held.
                derived = ws / 'build-universal'
                if derived.is_symlink() or derived.exists():
                    state.remove(derived)
                derived.symlink_to(tree)
                self.assertFalse(state.release_if_detached(ws, self.home))
                self.assertIn('track-1', lease_path.read_text())

                # Detached local build-universal (post finish_host APFS clone): lease is released.
                derived.unlink()
                derived.mkdir()
                self.assertTrue(state.release_if_detached(ws, self.home))
                self.assertEqual(lease_path.read_text(), '')

    def test_fail_host_cli_releases_one_job_lease_when_flagged(self):
        """A failed host build releases its one-job lease immediately instead of holding it until job exit."""
        tree = self.home / state.STATE_ROOT / state.ONE_JOB_STATE
        tree.mkdir(parents=True, exist_ok=True)
        lease_path = tree / state.ONE_JOB_LEASE
        lease_path.write_text(json.dumps({'tracking': 'track-fail', 'run': '102', 'worker': 12345}))
        env = {
            **os.environ,
            'HOME': str(self.home),
            'GITHUB_WORKSPACE': str(self.ws),
            'CMUX_NIGHTLY_KEEP_STATE': '1',
            'RUNNER_TRACKING_ID': 'track-fail',
            'GITHUB_JOB': 'nightly-next-build',
        }
        proc = subprocess.run(
            [sys.executable, str(ROOT / 'scripts/ci/nightly_build_state.py'), 'fail-host', str(self.host), '65'],
            env=env, check=True, capture_output=True, text=True, timeout=30,
        )
        self.assertIn('released its kept tree after build failure', proc.stdout)
        self.assertEqual(lease_path.read_text(), '')

    def test_start_derived_data_skips_one_job_lease_when_prebuilt_app_hit(self):
        """When nightly_prebuild.py take already exported CMUX_PREBUILT_APP=1, Start Release DerivedData
        empty clears local build-universal and exits 0 without acquiring or waiting on one-job."""
        import shutil
        ws = self.root / 'prebuilt-ws'
        (ws / 'scripts/ci').mkdir(parents=True)
        shutil.copy2(ROOT / 'scripts/ci/clear-dirs.sh', ws / 'scripts/ci/clear-dirs.sh')
        (ws / 'scripts/ci/nightly_build_state.py').write_text('import sys; sys.exit(99)\n')
        (ws / 'build-universal/stale').mkdir(parents=True)
        (ws / 'build-universal/stale/file').write_text('old')
        env = {
            'PATH': os.environ.get('PATH', '/usr/bin:/bin'),
            'HOME': str(self.home),
            'DECIDE_TRACK': 'nightly-next',
            'CMUX_NIGHTLY_KEEP_STATE': '1',
            'CMUX_PREBUILT_APP': '1',
        }
        proc = subprocess.run(
            ['bash', str(ROOT / 'scripts/ci/nightly-steps/app-start-release-derived-data-empty.sh')],
            cwd=ws, env=env, check=True, capture_output=True, text=True, timeout=30,
        )
        self.assertIn('CMUX_PREBUILT_APP=1', proc.stdout)
        self.assertTrue((ws / 'build-universal').is_dir())
        self.assertFalse((ws / 'build-universal/stale').exists())
        self.assertFalse((self.home / state.STATE_ROOT / state.ONE_JOB_STATE / state.ONE_JOB_LEASE).exists())

    def test_notices_and_prebuild_pack_wire_early_one_job_release(self):
        notices = (ROOT / 'scripts/ci/nightly-steps/app-third-party-notices.sh').read_text()
        self.assertIn('release-after-build', notices)
        pack = (ROOT / 'scripts/ci/nightly-steps/prebuild-pack.sh').read_text()
        self.assertIn('trap release_one_job EXIT', pack)
        self.assertIn('nightly_build_state.py', pack)
        self.assertIn('release', pack)


def _NBS_available_cpus():
    import math as _math
    import os as _os
    try:
        cpus = len(_os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = _os.cpu_count() or 1
    try:
        with open("/sys/fs/cgroup/cpu.max", encoding="utf-8") as fh:
            parts = fh.read().strip().split()
        if len(parts) == 2 and parts[0] != "max":
            quota, period = int(parts[0]), int(parts[1])
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, _math.ceil(quota / period)))
    except (OSError, ValueError):
        try:
            with open("/sys/fs/cgroup/cpu/cpu.cfs_quota_us", encoding="utf-8") as fq:
                quota = int(fq.read().strip())
            with open("/sys/fs/cgroup/cpu/cpu.cfs_period_us", encoding="utf-8") as fp:
                period = int(fp.read().strip())
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, _math.ceil(quota / period)))
        except (OSError, ValueError):
            pass
    return max(1, cpus)


def _NBS_worker_run(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    result = unittest.TestResult()
    unittest.TestSuite([cls(method_name)]).run(result)
    return (
        [(str(t), err) for t, err in result.errors],
        [(str(t), err) for t, err in result.failures],
        [(str(t), reason) for t, reason in result.skipped],
        [(str(t), err) for t, err in result.expectedFailures],
        [str(t) for t in result.unexpectedSuccesses],
    )


def _NBS_run_parallel_main():
    import multiprocessing as _mp
    import os as _os
    import threading as _threading
    import time as _time
    if (
        sys.platform != "linux"
        or not set(sys.argv[1:]).issubset({"-v", "--verbose"})
        or _os.environ.get("TEST_NIGHTLY_BUILD_STATE_SERIAL") == "1"
        or sys.modules.get(__name__) is None
        or "fork" not in _mp.get_all_start_methods()
        or _mp.current_process().daemon
        or _threading.active_count() != 1
    ):
        return False
    loader = unittest.defaultTestLoader
    parallel_work = []
    for name, obj in list(globals().items()):
        if (
            isinstance(obj, type)
            and issubclass(obj, unittest.TestCase)
            and obj is not unittest.TestCase
            and obj.__module__ == __name__
        ):
            for method_name in loader.getTestCaseNames(obj):
                parallel_work.append((name, method_name))
    workers = min(8, _NBS_available_cpus(), len(parallel_work))
    if len(parallel_work) < 2 or workers < 2:
        return False
    t0 = _time.monotonic()
    outcomes = []
    ctx = _mp.get_context("fork")
    pool = ctx.Pool(processes=workers)
    try:
        for outcome in pool.imap_unordered(_NBS_worker_run, parallel_work):
            outcomes.append(outcome)
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: forked test workers terminate immediately on abort
        raise
    else:
        pool.close()
        pool.join()  # bounded: every forked test worker already yielded its outcome
    failures = []
    errors = []
    skipped = 0
    expected_failures = 0
    unexpected_successes = []
    for w_errors, w_failures, w_skipped, w_xfail, w_xpass in outcomes:
        errors.extend(w_errors)
        failures.extend(w_failures)
        skipped += len(w_skipped)
        expected_failures += len(w_xfail)
        unexpected_successes.extend(w_xpass)
    total = len(outcomes)
    elapsed_total = _time.monotonic() - t0
    for case_id, detail in errors:
        sys.stderr.write(f"\nERROR: {case_id}\n{detail}\n")
    for case_id, detail in failures:
        sys.stderr.write(f"\nFAIL: {case_id}\n{detail}\n")
    for case_id in unexpected_successes:
        sys.stderr.write(f"\nUNEXPECTED SUCCESS: {case_id}\n")
    sys.stderr.write("\n----------------------------------------------------------------------\n")
    sys.stderr.write(f"Ran {total} tests in {elapsed_total:.3f}s\n\n")
    if errors or failures or unexpected_successes:
        parts = []
        if failures:
            parts.append(f"failures={len(failures)}")
        if errors:
            parts.append(f"errors={len(errors)}")
        if unexpected_successes:
            parts.append(f"unexpected successes={len(unexpected_successes)}")
        if skipped:
            parts.append(f"skipped={skipped}")
        if expected_failures:
            parts.append(f"expected failures={expected_failures}")
        sys.stderr.write(f"FAILED ({', '.join(parts)})\n")
    else:
        infos = []
        if skipped:
            infos.append(f"skipped={skipped}")
        if expected_failures:
            infos.append(f"expected failures={expected_failures}")
        suffix = f" ({', '.join(infos)})" if infos else ""
        sys.stderr.write(f"OK{suffix}\n")
    sys.stderr.flush()
    if errors or failures or unexpected_successes:
        sys.exit(1)
    return True


if __name__ == "__main__":
    if not _NBS_run_parallel_main():
        unittest.main()
