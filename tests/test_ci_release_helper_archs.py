#!/usr/bin/env python3
"""Run the Release helper handoff with fake compilers and real installers/checks."""
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest

import yaml
import sys
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import gh_expressions  # noqa: E402  (finds each ${{ }}: a regex cuts at a }} in a string)
import multiprocessing
import threading
import time

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = yaml.safe_load((ROOT / '.github/workflows/ci-macos.yml').read_text())


def expression(text, context):
    # The exercised workflow uses dotted outputs and the standard input override.
    if ' || ' in text:
        for part in text.split(' || '):
            value = expression(part, context)
            if value:
                return value
        return value
    if ' && ' in text:
        value = True
        for part in text.split(' && '):
            if not value:
                return value
            value = expression(part, context)
        return value
    if ' != ' in text:
        a, b = text.split(' != ', 1)
        return expression(a, context) != expression(b, context)
    if text.startswith("'") and text.endswith("'"):
        return text[1:-1]
    value = context
    for part in text.strip().split('.'):
        value = value.get(part, {})
    return value if not isinstance(value, dict) else ''


def render(value, context):
    return gh_expressions.STRIPPED.sub(lambda m: str(expression(m[1], context)), str(value))


class ReleaseHelperArchitectures(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='cmux-release-arch-')
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.bin = self.root / 'bin'
        self.bin.mkdir()
        self.app = self.root / 'build-universal/Build/Products/Release/cmux.app'
        for name in ['scripts/ci/release-build-archs.sh', 'scripts/ci/verify-binary-archs.sh',
                     'scripts/install-prebuilt-ghostty-cli-helper.sh',
                     # The Release build step sources its fleet-cache retry and reads the cache settings.
                     'scripts/ci/lib/fleet-cache-fallback.sh', 'scripts/ci/fleet-compilation-cache.sh']:
            dest = self.root / name
            dest.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(ROOT / name, dest)
            dest.chmod(0o755)
        self.tool('scripts/build-ghostty-cli-helper.sh', '''#!/bin/bash
set -eu
archs=""; out=""
while (( $# )); do
  case "$1" in
    --universal) archs="arm64 x86_64" ;;
    --target) shift; [[ "$1" == aarch64-macos ]] || exit 1; archs=arm64 ;;
    --output) shift; out="$1" ;;
    *) exit 2 ;;
  esac
  shift
done
printf '%s\\n' "$archs" > "$out"
chmod +x "$out"
''')
        self.tool('bin/lipo', '''#!/bin/bash
set -eu
if [[ "$1" == -archs ]]; then cat "$2"; exit; fi
file="$1"; shift
case "$1" in
  -thin)
    # Real lipo rejects -thin on a non-fat input.
    [[ "$(cat "$file")" == *" "* ]] || exit 1
    arch="$2"; [[ " $(cat "$file") " == *" $arch "* ]] || exit 1
    [[ "$3" == -output ]] || exit 2; printf '%s\\n' "$arch" > "$4" ;;
  -verify_arch)
    shift
    for arch in "$@"; do [[ " $(cat "$file") " == *" $arch "* ]] || exit 1; done ;;
  *) exit 2 ;;
esac
''')
        self.tool('bin/otool', '''#!/bin/bash
case "$2" in *ghostty-cli-helper*) sdk=15.5 ;; *) sdk=26.3 ;; esac
printf 'cmd LC_BUILD_VERSION\\n sdk %s\\n' "$sdk"
''')
        self.tool('bin/xcodebuild', '''#!/bin/bash
set -eu
if [[ "$1" == -version ]]; then printf 'Xcode 26.3\\nBuild version fixture\\n'; exit; fi
archs=""
for arg in "$@"; do case "$arg" in ARCHS=*) archs="${arg#ARCHS=}" ;; esac; done
[[ -n "$archs" ]] || exit 1
app=build-universal/Build/Products/Release/cmux.app
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources/bin"
for file in Contents/MacOS/cmux Contents/Resources/bin/cmux Contents/Resources/bin/cmux-diff-sidecar; do
  printf '%s\\n' "$archs" > "$app/$file"; chmod +x "$app/$file"
done
''')
        self.tool('bin/xcrun', '#!/bin/bash\nprintf "26C123\\n"\n')
        self.tool('bin/codesign', '#!/bin/bash\nexit 0\n')
        self.tool('scripts/verify-diff-sidecar-artifact.sh', '#!/bin/bash\nexit 0\n')
        self.tool('tests/test_install_cmux_tui_client.sh', '#!/bin/bash\nexit 0\n')
        self.tool('scripts/install-cmux-tui-client.sh', '''#!/bin/bash
set -eu
app="$1"; shift
[[ $# == 6 && "$1" == --manifest-url ]] || exit 2
[[ "$2" == https://example.test/fixture-manifest.json ]] || exit 2
shift 2
[[ "$1" == --expected-commit && "$2" == aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa ]] || exit 2
shift 2
[[ "$1" == --arch ]] || exit 2
case "$2" in arm64) archs=arm64 ;; universal) archs="arm64 x86_64" ;; *) exit 2 ;; esac
rm -f "$app/Contents/Resources/bin/cmux"
printf '%s\\n' "$archs" > "$app/Contents/Resources/bin/cmux"
chmod +x "$app/Contents/Resources/bin/cmux"
for alias in cmux-tui acpmux; do
  rm -f "$app/Contents/Resources/bin/$alias"
  ln -s cmux "$app/Contents/Resources/bin/$alias"
done
''')
        self.env = dict(os.environ, PATH=str(self.bin) + ':' + os.environ['PATH'],
                        RUNNER_TEMP=str(self.root), CMUX_CI_REQUIRED_MACOS_SDK_MAJOR='26')
        self.context = {'inputs': {'release_archs': 'default'}, 'vars': {'CI_RELEASE_BUILD_ARCHS': ''},
                        'steps': {}, 'needs': {}, 'github': {'token': 'fixture-no-token'}}

    def tool(self, name, content):
        dest = self.root / name
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_text(content)
        dest.chmod(0o755)

    def step(self, job, *, name=None, identifier=None):
        matches = [s for s in WORKFLOW['jobs'][job]['steps']
                   if (s.get('id') == identifier if identifier else name(s.get('name', '')))]
        self.assertEqual(len(matches), 1)
        return matches[0]

    def run_step(self, step):
        output = self.root / 'github-output'
        output.write_text('')
        env = dict(self.env, GITHUB_OUTPUT=str(output))
        env.update({k: render(v, self.context) for k, v in step.get('env', {}).items()})
        result = subprocess.run(['/bin/bash', '-e', '-c', step['run']], cwd=self.root,
                                env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL)
        self.assertEqual(result.returncode, 0, result.stdout)
        if step.get('id'):
            self.context['steps'][step['id']] = {'outputs': dict(line.split('=', 1)
                for line in output.read_text().splitlines() if '=' in line)}
        return result

    def produce(self, setting='', dispatch='default'):
        self.context['vars']['CI_RELEASE_BUILD_ARCHS'] = setting
        self.context['inputs']['release_archs'] = dispatch
        self.run_step(self.step('swift-package-tests', identifier='release-archs'))
        self.run_step(self.step('swift-package-tests', name=lambda n: n.startswith('Build ') and n.endswith('Ghostty CLI helper')))
        self.run_step(self.step('swift-package-tests', identifier='ghostty-helper-identity'))
        outputs = {k: render(v, self.context) for k, v in WORKFLOW['jobs']['swift-package-tests'].get('outputs', {}).items()}
        self.context['needs']['swift-package-tests'] = {'outputs': outputs}
        # Model a distinct consumer: producer step outputs are not in scope.
        self.context['steps'] = {}

    def consume(self):
        self.context['steps']['release-tui'] = {'outputs': {
            'commit': 'a' * 40,
            'manifest_url': 'https://example.test/fixture-manifest.json',
        }}
        self.run_step(self.step('release-build', name=lambda n: n == 'Build app (Release)'))
        self.run_step(self.step('release-build', name=lambda n: n.startswith('Install ') and ('Ghostty' in n or 'helpers' in n)))
        self.run_step(self.step('release-build', name=lambda n: n == 'Validate Release artifact slices'))

    def app_helper_fixture(self):
        steps = 'scripts/ci/nightly-steps/'
        entry = steps + 'app-bundle-chief-and-mobile-host.sh'
        for name in (entry, steps + 'last-good-mobile-host.sh', steps + 'stale-part.sh'):
            self.tool(name, (ROOT / name).read_text())
        (self.app / 'Contents/Resources').mkdir(parents=True)
        self.tool('scripts/ci/background_build.py', 'import sys\nassert sys.argv[1] == "join"\n')
        helpers = ('optchat-chief', 'mobile-host', 'screen-sharing-helper')
        for helper in helpers:
            self.tool(f'scripts/cmux-next/bundle-{helper}.sh',
                      f'#!/bin/bash\necho "{helper} $ARCHS" >> "$RUNNER_TEMP/phases"\n')
        self.env.update(CMUX_NEXT_OPTCHAT_CHIEF_PENDING_BIN='/chief', CMUX_NEXT_MOBILE_HOST_PENDING_BIN='/host',
                        CMUX_NEXT_SCREEN_HELPER_PENDING_BIN='/screen', NIGHTLY_COMPONENT_GATES='', GITHUB_STEP_SUMMARY='')
        return entry, helpers

    def test_app_helpers_require_the_release_matrix_slices(self):
        # release.yml builds each helper for matrix.arch. Capture what all three Xcode phases require.
        entry, helpers = self.app_helper_fixture()
        phases = self.root / 'phases'
        for archs in ('arm64', 'x86_64', 'arm64 x86_64'):
            with self.subTest(archs=archs):
                phases.write_text('')
                self.env['NIGHTLY_COMPILE_ARCHS'] = archs
                self.run_step({'run': 'bash ' + entry})
                self.assertEqual(phases.read_text().splitlines(), [f'{helper} {archs}' for helper in helpers])

    def test_intel_host_fallback_uses_the_intel_cache(self):
        entry, _ = self.app_helper_fixture()
        self.tool('scripts/ci/background_build.py', 'import sys\nsys.exit(sys.argv[-1] == "mobile-host")\n')
        for key in ('x86_64', 'arm64-x86_64'):
            self.tool(f'cache/source/{key}/cmux-mobile-host', key)
        self.tool('scripts/cmux-next/bundle-mobile-host.sh',
                  '#!/bin/bash\ncp "$CMUX_NEXT_MOBILE_HOST_BIN" "$RUNNER_TEMP/chosen"\n')
        self.env.update(NIGHTLY_COMPILE_ARCHS='x86_64', CMUX_NEXT_MOBILE_HOST_CACHE=str(self.root / 'cache'))
        self.run_step({'run': 'bash ' + entry})
        self.assertEqual((self.root / 'chosen').read_text(), 'x86_64')

    def test_unknown_app_helper_archs_fail_before_join(self):
        entry, _ = self.app_helper_fixture()

        self.tool('scripts/ci/background_build.py', 'raise AssertionError("unexpected join")\n')
        for invalid in ('', 'i386'):
            with self.subTest(invalid=invalid):
                result = subprocess.run(['bash', entry], cwd=self.root, text=True, capture_output=True,
                                        env=dict(self.env, NIGHTLY_COMPILE_ARCHS=invalid))
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertIn('NIGHTLY_COMPILE_ARCHS', result.stderr)

    def test_architecture_policy_flows_through_producer_and_consumer(self):
        for setting, dispatch, expected in [('', 'default', 'arm64 x86_64'), ('arm64', 'default', 'arm64'),
                ('arm64', 'universal', 'arm64 x86_64'), ('universal', 'arm64', 'arm64')]:
            with self.subTest(setting=setting, dispatch=dispatch):
                self.produce(setting, dispatch)
                self.consume()
                for file in ['Contents/MacOS/cmux', 'Contents/Resources/bin/ghostty', 'Contents/Resources/bin/cmux-tui']:
                    self.assertEqual((self.app / file).read_text().strip(), expected)

    def test_wrong_architecture_helper_is_rejected(self):
        self.produce('arm64')
        (self.root / 'ghostty-cli-helper/ghostty').write_text('arm64 x86_64\n')
        with self.assertRaises(AssertionError):
            self.consume()

    def test_missing_producer_policy_fails_closed(self):
        self.produce('arm64')
        self.context['needs']['swift-package-tests']['outputs'] = {}
        with self.assertRaises(AssertionError):
            self.consume()
        self.assertFalse(self.app.exists())

    def test_invalid_policy_rejects_before_building(self):
        with self.assertRaises(AssertionError):
            self.produce('invalid')
        self.assertFalse((self.root / 'ghostty-cli-helper/ghostty').exists())

    def test_installer_default_still_requires_universal(self):
        self.app.joinpath('Contents').mkdir(parents=True)
        helper = self.root / 'helper'
        for archs, success in [('arm64 x86_64', True), ('arm64', False)]:
            helper.write_text(archs + '\n')
            result = subprocess.run(['/bin/bash', str(self.root / 'scripts/install-prebuilt-ghostty-cli-helper.sh'),
                str(helper), str(self.app)], env=self.env, capture_output=True, stdin=subprocess.DEVNULL)
            self.assertEqual(result.returncode == 0, success)



def _available_cpus():
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    try:
        raw = Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").strip().split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
    except (OSError, ValueError):
        pass
    return max(1, cpus)


def _run_one_parallel_test(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    suite = unittest.TestSuite([cls(method_name)])
    result = unittest.TestResult()
    suite.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _run_parallel_main():
    t0 = time.monotonic()
    loader = unittest.defaultTestLoader
    work = []
    seen = set()
    for obj in list(globals().values()):
        if (
            isinstance(obj, type)
            and issubclass(obj, unittest.TestCase)
            and obj is not unittest.TestCase
            and obj.__module__ == __name__
            and globals().get(obj.__name__) is obj
            and obj not in seen
        ):
            seen.add(obj)
            for method in loader.getTestCaseNames(obj):
                work.append((obj.__name__, method))
    work.sort()
    workers = min(len(work), min(_available_cpus(), 8))
    if workers < 2:
        unittest.main()
        return 0

    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0

    ctx = multiprocessing.get_context("fork")
    pool = ctx.Pool(processes=workers)
    try:
        for ran, fails, errs, sk, xf, xp in pool.imap_unordered(_run_one_parallel_test, work, chunksize=1):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: fork workers run finite test methods
        raise
    else:
        pool.close()
        pool.join()  # bounded: fork workers run finite test methods

    elapsed = time.monotonic() - t0
    out = sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"ERROR: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"FAIL: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    out.write("-" * 70 + "\n")
    out.write(f"Ran {total_run} test{'' if total_run == 1 else 's'} in {elapsed:.3f}s\n\n")
    infos = []
    ok = not all_failures and not all_errors and not total_xpass
    out.write("OK" if ok else "FAILED")
    if all_failures:
        infos.append(f"failures={len(all_failures)}")
    if all_errors:
        infos.append(f"errors={len(all_errors)}")
    if total_skipped:
        infos.append(f"skipped={total_skipped}")
    if total_xfail:
        infos.append(f"expected failures={total_xfail}")
    if total_xpass:
        infos.append(f"unexpected successes={total_xpass}")
    if infos:
        out.write(f" ({', '.join(infos)})")
    out.write("\n")
    out.flush()
    return 0 if ok else 1


if __name__ == "__main__":
    if (
        unittest.main is unittest.TestProgram
        and set(sys.argv[1:]).issubset({"-v", "--verbose"})
        and os.environ.get('TEST_CI_RELEASE_HELPER_ARCHS_SERIAL') != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
