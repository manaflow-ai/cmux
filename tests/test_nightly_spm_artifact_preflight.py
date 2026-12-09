#!/usr/bin/env python3
"""The nightly builds only from Swift package artifacts its own SourcePackages holds.

Run 43304572615 (runner cmux7s-mac-mini-glaeda-nightly-only-5) failed with "There is no XCFramework found at
.../cmux-nightly-next/cmux7s-mac-mini-glaeda-nightly-only-2/.../SourcePackages/artifacts/iroh-ffi/Iroh/
Iroh.xcframework": the Mac's host build root had seeded its SourcePackages from slot -2's tree, workspace-state.json
and all, so every slot read slot -2's artifacts, and those were gone. This pins both halves of the fix:
- a seeded host tree keeps no other tree's workspace-state.json (nightly_build_state.seed_packages);
- before xcodebuild, spm_artifact_preflight.py finds an artifact that is missing or recorded outside the tree,
  drops the artifact state and resolves again with the build's own -clonedSourcePackagesDirPath.
"""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'scripts/ci'))
import nightly_build_state as state  # noqa: E402
import spm_artifact_preflight as preflight  # noqa: E402
import swiftpm_prefetch_binary_artifacts as prefetch  # noqa: E402

PREFLIGHT = ROOT / 'scripts/ci/spm_artifact_preflight.py'
BUILD_STEP = ROOT / 'scripts/ci/nightly-steps/app-build-release.sh'
IROH_PACKAGE = 'let package = Package(targets: [\n  .binaryTarget(\n    name: "Iroh",\n    url: "https://x/Iroh.zip", checksum: "0")\n])\n'

# iroh-ffi's Package.swift at the pin of Package.resolved (ee19f156667c, 1.2.0-cmux.1.ios17), the lines that select
# its binary, verbatim: ONE target `Iroh`, declared in 2 ways. SwiftPM takes `path:` only where a locally built
# xcframework is in the package's folder; a checkout has none, so the build gets the release zip in artifacts/.
IROH_FFI_PACKAGE = r'''let packageDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let localBuiltBinaries = [
    "Iroh.xcframework/macos-arm64_x86_64/Iroh.framework/Versions/A/Iroh",
    "Iroh.xcframework/macos-x86_64_arm64/Iroh.framework/Versions/A/Iroh",
    // Continue recognizing locally built artifacts from before Intel support.
    "Iroh.xcframework/macos-arm64/Iroh.framework/Versions/A/Iroh",
].map { packageDir.appendingPathComponent($0) }
let forceRemote = ProcessInfo.processInfo.environment["IROH_FORCE_REMOTE_XCFRAMEWORK"] != nil
let useLocalXcframework = !forceRemote
    && localBuiltBinaries.contains { FileManager.default.fileExists(atPath: $0.path) }

let irohBinary: Target = useLocalXcframework
    ? .binaryTarget(
        name: "Iroh",
        path: "Iroh.xcframework")
    : .binaryTarget(
        name: "Iroh",
        url: "https://github.com/\(releaseRepository)/releases/download/\(releaseTag)/IrohLib.xcframework.zip",
        checksum: releaseChecksum)
'''


def write_state(source_packages: Path, artifact_path: Path) -> None:
    source_packages.mkdir(parents=True, exist_ok=True)
    (source_packages / 'workspace-state.json').write_text(json.dumps({'version': 6, 'object': {
        'artifacts': [{'packageRef': {'identity': 'iroh-ffi', 'kind': 'remoteSourceControl'},
                       'targetName': 'Iroh', 'path': str(artifact_path)}],
        'dependencies': [{'packageRef': {'identity': 'iroh-ffi', 'kind': 'remoteSourceControl',
                                         'location': 'https://github.com/manaflow-ai/iroh-ffi.git'},
                          'subpath': 'iroh-ffi', 'state': {'name': 'sourceControlCheckout'}}]}}))
    checkout = source_packages / 'checkouts/iroh-ffi'
    checkout.mkdir(parents=True, exist_ok=True)
    (checkout / 'Package.swift').write_text(IROH_PACKAGE)


class SpmArtifactPreflight(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.packages = self.root / 'host/SourcePackages'
        self.own = self.packages / 'artifacts/iroh-ffi/Iroh/Iroh.xcframework'

    def run_preflight(self, *resolve):
        args = [sys.executable, '-I', str(PREFLIGHT), str(self.packages)]
        if resolve:
            args += ['--', *resolve]
        return subprocess.run(args, capture_output=True, text=True)

    def resolver(self):
        """A stand-in for xcodebuild -resolvePackageDependencies: writes the artifact and a state naming it."""
        script = self.root / 'resolve.py'
        script.write_text(
            'import json, pathlib, sys\n'
            'sp = pathlib.Path(sys.argv[1])\n'
            "art = sp / 'artifacts/iroh-ffi/Iroh/Iroh.xcframework'\n"
            'art.mkdir(parents=True, exist_ok=True)\n'
            "(sp / 'workspace-state.json').write_text(json.dumps({'object': {'artifacts': [{'path': str(art)}]}}))\n")
        return [sys.executable, '-I', str(script), str(self.packages)]

    def test_another_trees_artifact_path_resolves_again(self):
        # The host tree, seeded from slot -2, still names slot -2's artifacts, which are gone.
        other = self.root / 'Caches/cmux-nightly-next/runner-2/id/SourcePackages/artifacts/iroh-ffi/Iroh/Iroh.xcframework'
        write_state(self.packages, other)
        self.own.mkdir(parents=True)
        found = preflight.problems(self.packages, [])
        self.assertTrue(any('outside' in problem for problem in found), found)
        result = self.run_preflight(*self.resolver())
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('resolving again', result.stdout)
        recorded = json.loads((self.packages / 'workspace-state.json').read_text())['object']['artifacts'][0]['path']
        self.assertEqual(Path(recorded), self.own)
        self.assertEqual(preflight.problems(self.packages, []), [])

    def test_a_declared_binary_target_without_its_xcframework_resolves_again(self):
        write_state(self.packages, self.own)  # recorded in place, but the directory is gone
        found = preflight.problems(self.packages, [])
        self.assertTrue(any('Iroh.xcframework is missing' in problem for problem in found), found)
        result = self.run_preflight(*self.resolver())
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue(self.own.is_dir())

    def test_a_pin_in_package_resolved_needs_its_binary_target(self):
        # No workspace-state.json: the pins in Package.resolved still name the checkout's binary targets.
        checkout = self.packages / 'checkouts/iroh-ffi'
        checkout.mkdir(parents=True)
        (checkout / 'Package.swift').write_text(IROH_PACKAGE)
        resolved = self.root / 'Package.resolved'
        resolved.write_text(json.dumps({'pins': [{'identity': 'iroh-ffi',
                                                  'location': 'https://github.com/manaflow-ai/iroh-ffi.git'}]}))
        self.assertTrue(preflight.problems(self.packages, [resolved]))
        self.own.mkdir(parents=True)
        self.assertEqual(preflight.problems(self.packages, [resolved]), [])

    def local_packages(self):
        """An app whose Xcode project names one local package (CmuxNext, with the CCmuxAppFFI binary target) that
        depends on another by path (CmuxVNCWebRTC, with WebRTC); no workspace-state.json, no Package.resolved."""
        app = self.root / 'app'
        project = app / 'cmux.xcodeproj'
        project.mkdir(parents=True)
        (project / 'project.pbxproj').write_text(
            '/* Begin XCLocalSwiftPackageReference section */\n'
            '\t\tA1 /* XCLocalSwiftPackageReference "Packages/macOS/CmuxNext" */ = {\n'
            '\t\t\tisa = XCLocalSwiftPackageReference;\n'
            '\t\t\trelativePath = Packages/macOS/CmuxNext;\n\t\t};\n')
        root = app / 'Packages/macOS/CmuxNext'
        root.mkdir(parents=True)
        (root / 'Package.swift').write_text(
            'let appFFI: Target = .binaryTarget(\n    name: "CCmuxAppFFI",\n    url: appFFIPin.url,\n'
            '    checksum: appFFIPin.checksum\n)\n'
            'let package = Package(dependencies: [\n    .package(path: "../../Shared/CmuxVNCWebRTC"),\n'
            '    .package(url: "https://github.com/getsentry/sentry-cocoa", from: "8.0.0"),\n], targets: [appFFI])\n')
        webrtc = app / 'Packages/Shared/CmuxVNCWebRTC'
        webrtc.mkdir(parents=True)
        (webrtc / 'Package.swift').write_text(
            'let package = Package(targets: [\n        // .binaryTarget(name: "Retired", url: "https://x/R.zip", checksum: "0"),\n'
            '        .binaryTarget(\n            name: "WebRTC",\n'
            '            url: "https://github.com/stasel/WebRTC/releases/download/154.0.0/WebRTC-M154.xcframework.zip",\n'
            '            checksum: "a2"\n        ),\n'
            '        .binaryTarget(name: "LocalKit", path: "Frameworks/LocalKit.xcframework"),\n])\n')
        (webrtc / 'Frameworks/LocalKit.xcframework').mkdir(parents=True)
        (self.packages / 'checkouts').mkdir(parents=True)
        return project, [self.packages / 'artifacts/cmuxnext/CCmuxAppFFI/CCmuxAppFFI.xcframework',
                         self.packages / 'artifacts/cmuxvncwebrtc/WebRTC/WebRTC.xcframework']

    def test_a_local_packages_missing_xcframework_resolves_again_without_workspace_state(self):
        # F1 on #42238: the seed drops workspace-state.json and Package.resolved pins only remote packages, so a
        # local package's binary target (WebRTC, the root's CCmuxAppFFI) is found from the manifests themselves.
        project, wanted = self.local_packages()
        self.assertFalse((self.packages / 'workspace-state.json').exists())
        found = preflight.problems(self.packages, [], [project])
        for path in wanted:
            self.assertTrue(any(f'{path} is missing' in problem for problem in found), found)
        script = self.root / 'resolve_local.py'
        script.write_text('import pathlib, sys\nfor p in sys.argv[1:]: pathlib.Path(p).mkdir(parents=True)\n')
        result = subprocess.run([sys.executable, '-I', str(PREFLIGHT), str(self.packages), '--xcodeproj', str(project),
                                 '--', sys.executable, '-I', str(script), *map(str, wanted)],
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('resolving again', result.stdout)
        self.assertIn('cmuxvncwebrtc/WebRTC/WebRTC.xcframework is missing', result.stdout)

    def test_local_packages_with_every_xcframework_in_place_pass(self):
        project, wanted = self.local_packages()
        for path in wanted:
            path.mkdir(parents=True)
        self.assertEqual(preflight.problems(self.packages, [], [project]), [])
        result = subprocess.run([sys.executable, '-I', str(PREFLIGHT), str(self.packages), '--xcodeproj', str(project),
                                 '--', 'false'], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertNotIn('resolving again', result.stdout)

    def test_a_recorded_artifact_at_an_old_checksum_resolves_again(self):
        # NIGHTLY prebuilds 48362972296, 48364113067, 48365329391 (2026-12-09): the tip pin built CCmuxAppFFI from
        # source under its release url, workspace-state.json kept that zip's checksum, the release's zip has another,
        # and SwiftPM refused the build ("artifact of binary target 'CCmuxAppFFI' has changed checksum").
        project, wanted = self.local_packages()
        for path in wanted:
            path.mkdir(parents=True)
        url = 'https://github.com/manaflow-ai/cmux/releases/download/cmux-app-ffi-1/CCmuxAppFFI.xcframework.zip'
        pin = self.root / 'app/Packages/macOS/CmuxNext/app-ffi-pin.json'
        pin.write_text(json.dumps({'url': url, 'checksum': 'e1' * 32}))
        ffi = next(path for path in wanted if path.name == 'CCmuxAppFFI.xcframework')
        state_doc = {'version': 6, 'object': {'dependencies': [], 'artifacts': [
            {'packageRef': {'identity': 'cmuxnext', 'kind': 'fileSystem'}, 'targetName': 'CCmuxAppFFI',
             'source': {'type': 'remote', 'url': url, 'checksum': 'b2' * 32}, 'path': str(ffi)}]}}
        (self.packages / 'workspace-state.json').write_text(json.dumps(state_doc))
        found = preflight.problems(self.packages, [], [project])
        self.assertTrue(any('CCmuxAppFFI at checksum b2b2b2b2b2b2' in problem
                            and 'pins e1e1e1e1e1e1' in problem for problem in found), found)
        state_doc['object']['artifacts'][0]['source']['checksum'] = 'e1' * 32
        (self.packages / 'workspace-state.json').write_text(json.dumps(state_doc))
        self.assertEqual(preflight.problems(self.packages, [], [project]), [])

    def test_a_local_path_binary_target_must_exist_in_its_package(self):
        project, wanted = self.local_packages()
        for path in wanted:
            path.mkdir(parents=True)
        local = self.root / 'app/Packages/Shared/CmuxVNCWebRTC/Frameworks/LocalKit.xcframework'
        local.rmdir()
        found = preflight.problems(self.packages, [], [project])
        self.assertTrue(any(f'{local} is missing' in problem for problem in found), found)

    def iroh_ffi_checkout(self):
        """The pinned iroh-ffi checkout as the nightly's tree has it: the real manifest's 2 declarations of `Iroh`."""
        checkout = self.packages / 'checkouts/iroh-ffi'
        checkout.mkdir(parents=True)
        (checkout / 'Package.swift').write_text(IROH_FFI_PACKAGE)
        resolved = self.root / 'Package.resolved'
        resolved.write_text(json.dumps({'pins': [{'identity': 'iroh-ffi',
                                                  'location': 'https://github.com/manaflow-ai/iroh-ffi.git'}]}))
        return checkout, resolved

    def test_a_target_declared_by_path_or_url_is_in_place_from_its_release_zip(self):
        # Nightly push runs 43375104895 and 43375861824: the build stopped at "checkouts/iroh-ffi/Iroh.xcframework
        # is missing (iroh-ffi declares binary target Iroh at Iroh.xcframework)" with the artifact in artifacts/.
        _checkout, resolved = self.iroh_ffi_checkout()
        self.own.mkdir(parents=True)
        self.assertEqual(preflight.problems(self.packages, [resolved]), [])

    def test_a_target_declared_by_path_or_url_comes_back_with_a_resolve(self):
        # Nothing is there: the artifact a resolve can bring is the one that is asked for, never the path in the
        # checkout, which no resolve fills.
        checkout, resolved = self.iroh_ffi_checkout()
        found = preflight.problems(self.packages, [resolved])
        self.assertEqual(found, [f'{self.own} is missing (iroh-ffi declares binary target Iroh)'])
        result = subprocess.run([sys.executable, '-I', str(PREFLIGHT), str(self.packages), '--resolved', str(resolved),
                                 '--', *self.resolver()], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('resolving again', result.stdout)
        self.assertNotIn(str(checkout / 'Iroh.xcframework'), result.stdout)
        self.assertEqual(preflight.problems(self.packages, [resolved]), [])

    def test_a_target_declared_by_path_or_url_is_in_place_from_its_local_build(self):
        # A source checkout that was built: SwiftPM takes the `path:` form, and artifacts/ holds nothing of it.
        checkout, resolved = self.iroh_ffi_checkout()
        (checkout / 'Iroh.xcframework').mkdir()
        self.assertEqual(preflight.problems(self.packages, [resolved]), [])

    def test_checkouts_are_read_when_no_package_resolved_pins_them(self):
        checkout = self.packages / 'checkouts/iroh-ffi'
        checkout.mkdir(parents=True)
        (checkout / 'Package.swift').write_text(IROH_PACKAGE)
        found = preflight.problems(self.packages, [])
        self.assertTrue(any('iroh-ffi/Iroh/Iroh.xcframework is missing' in problem for problem in found), found)

    def test_a_complete_tree_does_not_resolve(self):
        write_state(self.packages, self.own)
        self.own.mkdir(parents=True)
        result = self.run_preflight('false')
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertNotIn('resolving again', result.stdout)
        self.assertTrue((self.packages / 'workspace-state.json').is_file())

    def test_a_resolve_that_leaves_it_missing_fails(self):
        write_state(self.packages, self.own)
        result = self.run_preflight('true')
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('still missing', result.stdout)
        # The checkouts stay; only the artifact state went.
        self.assertTrue((self.packages / 'checkouts/iroh-ffi/Package.swift').is_file())

    def test_resolve_can_remove_a_cached_dependency(self):
        # Run 44847411222 resolved the current graph without Iroh, but the preflight
        # retained the old workspace's Iroh requirement and rejected the successful resolve.
        for pins in ([], [{'identity': 'current', 'location': 'https://x/current.git'}]):
            with self.subTest(pins=pins):
                write_state(self.packages, self.own)
                resolved = self.root / 'Package.resolved'
                resolved.write_text(json.dumps({'pins': pins}))
                script = self.root / 'resolve_removed.py'
                script.write_text(
                    'import json, pathlib, sys\n'
                    "(pathlib.Path(sys.argv[1]) / 'workspace-state.json').write_text(\n"
                    "    json.dumps({'object': {'dependencies': [], 'artifacts': []}}))\n")
                result = subprocess.run(
                    [sys.executable, '-I', str(PREFLIGHT), str(self.packages),
                     '--resolved', str(resolved), '--', sys.executable, '-I', str(script), str(self.packages)],
                    capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn('resolving again', result.stdout)
                self.assertFalse(self.own.exists())
                self.assertTrue((self.packages / 'checkouts/iroh-ffi/Package.swift').is_file())

    def test_resolved_empty_graph_ignores_unused_checkouts_without_pins(self):
        write_state(self.packages, self.own)
        (self.packages / 'workspace-state.json').write_text(
            json.dumps({'object': {'dependencies': [], 'artifacts': []}}))
        self.assertEqual(preflight.problems(self.packages, []), [])

    def test_resolve_cannot_hide_a_current_local_artifact(self):
        project, _wanted = self.local_packages()
        script = self.root / 'resolve_empty.py'
        script.write_text(
            'import json, pathlib, sys\n'
            "(pathlib.Path(sys.argv[1]) / 'workspace-state.json').write_text(\n"
            "    json.dumps({'object': {'dependencies': [], 'artifacts': []}}))\n")
        result = subprocess.run(
            [sys.executable, '-I', str(PREFLIGHT), str(self.packages), '--xcodeproj', str(project),
             '--', sys.executable, '-I', str(script), str(self.packages)], capture_output=True, text=True)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('CCmuxAppFFI.xcframework is missing', result.stdout)
        self.assertIn('WebRTC.xcframework is missing', result.stdout)

    def test_resolve_cannot_hide_a_current_pinned_artifact(self):
        _checkout, resolved = self.iroh_ffi_checkout()
        result = subprocess.run(
            [sys.executable, '-I', str(PREFLIGHT), str(self.packages), '--resolved', str(resolved),
             '--', 'true'], capture_output=True, text=True)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('Iroh.xcframework is missing', result.stdout)

    def test_seeded_host_tree_keeps_no_other_trees_workspace_state(self):
        slot = self.root / 'Caches/cmux-nightly-next/runner-2/id/SourcePackages'
        write_state(slot, slot / 'artifacts/iroh-ffi/Iroh/Iroh.xcframework')
        workspace = self.root / 'workspace'
        workspace.mkdir()
        (workspace / '.spm-cache').symlink_to(slot, target_is_directory=True)
        state.seed_packages(self.packages, workspace)
        self.assertTrue((self.packages / 'checkouts/iroh-ffi/Package.swift').is_file())
        self.assertFalse((self.packages / 'workspace-state.json').exists())

    def test_release_build_runs_the_preflight_with_its_own_package_dir(self):
        text = BUILD_STEP.read_text()
        call = text.find('scripts/ci/spm_artifact_preflight.py .spm-cache')
        self.assertGreater(call, text.find('source scripts/ci/nightly-steps/app-host-build-root.sh'))
        self.assertLess(call, text.find('run_release_build 0'))
        resolve = text[call:text.find('\n)', call)]
        self.assertIn('xcodebuild -resolvePackageDependencies', resolve)
        self.assertIn('-clonedSourcePackagesDirPath .spm-cache', resolve)
        self.assertIn('-packageCachePath "$PWD/.spm-cache/.package-cache"', resolve)
        self.assertIn('--xcodeproj cmux.xcodeproj', resolve)
        self.assertIn('cd "$build_root"', text[text.rfind('(', 0, call):call])


class FromSourceArtifactReachesTheBuildRootCache(unittest.TestCase):
    """Run 47487073551 (nightly-next-one, cmux30, 2026-12-05): no release of cmux-app-ffi-494d5036bb18 was out, so
    nightly-app-ffi-tip-pin.sh compiled CCmuxAppFFI and seeded it only into SwiftPM's default cache. The Release
    build resolves with -packageCachePath BUILD_ROOT/.spm-cache/.package-cache, so SwiftPM downloaded the release
    URL (404) and the step failed with ".spm-cache/artifacts/cmuxnext/CCmuxAppFFI/CCmuxAppFFI.xcframework is
    missing". The fix: the from-source zip goes into the host's checksum-keyed store too, and the build seeds its
    own package cache from that store before the resolve."""

    URL = 'https://github.com/manaflow-ai/cmux/releases/download/cmux-app-ffi-494d/CCmuxAppFFI.xcframework.zip'

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.zip = self.root / 'out/CCmuxAppFFI.xcframework.zip'
        self.zip.parent.mkdir()
        self.zip.write_bytes(b'locally built CCmuxAppFFI')
        self.checksum = prefetch.sha256(self.zip)

    def install(self, *extra):
        return subprocess.run([sys.executable, '-I', str(ROOT / 'scripts/ci/swiftpm_prefetch_binary_artifacts.py'),
                               '--install-built', self.URL, str(self.zip), self.checksum,
                               '--cache', str(self.root / 'default-cache'), *extra],
                              capture_output=True, text=True)

    def test_a_from_source_zip_seeds_another_cache_without_a_download(self):
        store = self.root / 'store'
        result = self.install('--store', str(store))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue((self.root / 'default-cache' / prefetch.swiftpm_cache_key(self.URL)).is_file())

        def no_release(url, destination):
            raise AssertionError(f'downloaded {url}: the release does not exist (404)')

        build_root_cache = self.root / 'build-root/.spm-cache/.package-cache/artifacts'
        # seed() skips a directory with no Package.swift; `collect` stands in for reading this one's graph.
        (self.root / 'Package.swift').write_text('')
        missed = prefetch.seed([self.root], store, build_root_cache, download=no_release,
                               collect=lambda *_args: [(self.URL, self.checksum)])
        self.assertEqual(missed, 0)
        entry = build_root_cache / prefetch.swiftpm_cache_key(self.URL)
        self.assertEqual(prefetch.sha256(entry), self.checksum)

    def test_the_store_defaults_to_the_environments(self):
        store = self.root / 'env-store'
        result = subprocess.run(
            [sys.executable, '-I', str(ROOT / 'scripts/ci/swiftpm_prefetch_binary_artifacts.py'),
             '--install-built', self.URL, str(self.zip), self.checksum, '--cache', str(self.root / 'c')],
            capture_output=True, text=True, env={'PATH': '/usr/bin:/bin', 'CMUX_SWIFTPM_ARTIFACT_STORE': str(store)})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue((store / 'sha256' / f'{self.checksum}.zip').is_file())

    def test_the_release_build_seeds_its_own_package_cache_before_the_resolve(self):
        text = BUILD_STEP.read_text()
        # The call, not the definition (which also starts a line with the name).
        seed_call = text.find('\nseed_build_root_package_cache', text.find('seed_build_root_package_cache() {') + 1)
        self.assertGreater(seed_call, text.find('source scripts/ci/nightly-steps/app-host-build-root.sh'))
        self.assertLess(seed_call, text.find('spm_artifact_preflight 2>&1'))
        body = text[text.find('seed_build_root_package_cache() {'):seed_call]
        # The cache it seeds is the one -packageCachePath names, under the build root.
        self.assertIn('--cache "$build_root/.spm-cache/.package-cache/artifacts"', body)
        self.assertIn('-packageCachePath "$PWD/.spm-cache/.package-cache"', text)
        self.assertIn('|| true', body)


if __name__ == '__main__':
    unittest.main()
