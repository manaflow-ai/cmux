"""The nightly-next tick's checkouts are bounded and tried once more.

A tick that dies in a checkout promotes nothing until the next tick. On 2026-11-26 four ticks
(45775908335, 45777304889, 45779080244, 45779574719) died in "Checkout the gh rate-limit wait" on
"Operation too slow" after 65-212 s, minutes after the same runner's first checkout fetched.

On a slow disk the bound is the file writes, not the fetch: on 2026-12-06 (slow-disk hosts, 15:37-17:32Z) the
84,606-file feat-cmux-next tree took 4-12 min, the 2-minute mirror step and every 4-minute try timed out,
each starting over, and ticks 47668050318, 47671353803 and 47678594877 failed in checkout. So a first
try has up to 8 minutes, the mirror steps up to 6, and the mirror steps write the tooling as a sparse
tree of scripts/ and .github/ (every object local, so no promisor fetch), which must hold every
.tick-tooling path the workflow uses.
"""
import os
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / '.github/workflows/nightly-next-tick.yml'


def checkouts(job):
    return [s for s in job['steps'] if str(s.get('uses', '')).startswith('actions/checkout@')]


class TickCheckoutRetryTest(unittest.TestCase):
    def setUp(self):
        self.text = WORKFLOW.read_text()
        self.jobs = yaml.safe_load(self.text)['jobs']

    def test_every_checkout_is_bounded_and_retried_once(self):
        for name in ('request', 'unstick'):
            with self.subTest(job=name):
                steps = checkouts(self.jobs[name])
                self.assertEqual(len(steps) % 2, 0)
                for first, retry in zip(steps[::2], steps[1::2]):
                    self.assertIn('id', first)
                    self.assertTrue(first['continue-on-error'])
                    self.assertLessEqual(first['timeout-minutes'], 8)
                    self.assertEqual(retry['if'], f"steps.{first['id']}.outcome == 'failure'")
                    self.assertLessEqual(retry['timeout-minutes'], 4)
                    self.assertNotIn('continue-on-error', retry)
                    self.assertEqual(retry['with'], first['with'])

    def test_the_mirror_steps_are_bounded_and_serve_the_tooling_sparse(self):
        for name in ('request', 'unstick'):
            with self.subTest(job=name):
                mirror = next(s for s in self.jobs[name]['steps'] if s.get('id') == 'mirror')
                self.assertTrue(mirror['continue-on-error'])
                self.assertLessEqual(mirror['timeout-minutes'], 6)
                self.assertIn('sparse-checkout set --cone', mirror['run'])
        request = next(s for s in self.jobs['request']['steps'] if s.get('id') == 'mirror')['run']
        self.assertIn('git -C "$src" update-ref --no-deref HEAD "$sha"', request)
        self.assertIn('git -C "$tool_dir" sparse-checkout set --cone scripts .github', request)
        self.assertRegex(request, r'git -C "\$tool_dir" [^\n]*checkout [^\n]*"\$TOOLS_SHA"')
        self.assertNotRegex(request, r'(?m)^[^#\n]*checkout [^\n]*"\$sha"')
        unstick = next(s for s in self.jobs['unstick']['steps'] if s.get('id') == 'mirror')['run']
        self.assertIn('sparse-checkout set --cone scripts .github', unstick)

    def test_tick_history_and_pinned_checkout(self):
        steps = self.jobs['request']['steps']
        by_id = {step['id']: step for step in steps if 'id' in step}
        mirror, rolling, materialize, fallback, request = (
            by_id[key] for key in ('mirror', 'rolling', 'mirror-source', 'mirror-source-fallback', 'request'))
        order = [rolling, materialize, fallback, request]
        self.assertEqual(sorted(order, key=steps.index), order)
        self.assertEqual(materialize['if'], request['if'] + " && steps.mirror.outputs.served == 'true'")
        self.assertEqual(request['if'], "vars.NIGHTLY_NEXT_TRAIN != 'on' && steps.rolling.outputs.go != 'false'")
        self.assertTrue(materialize['continue-on-error'])
        self.assertLessEqual(materialize['timeout-minutes'], 6)
        self.assertEqual(materialize['env']['TICK_SOURCE_SHA'], '${{ steps.mirror.outputs.sha }}')
        self.assertEqual(fallback['if'], "steps.mirror-source.outcome == 'failure'")
        self.assertEqual(fallback['with']['ref'], '${{ steps.mirror.outputs.sha }}')
        self.assertEqual(fallback['with']['path'], '.tick-source')
        self.assertIn('steps.mirror.outputs.sha || inputs.sha', by_id['checkout']['with']['ref'])
        self.assertEqual(rolling['working-directory'], "${{ steps.mirror.outputs.served == 'true' && '.tick-history' || '.' }}")
        self.assertEqual(request['env']['TICK_SOURCE_DIR'], "${{ steps.mirror-source.outcome == 'failure' && '.tick-source' || steps.mirror.outputs.served == 'true' && '.tick-history' || '.' }}")
        self.assertIn('"$tick_root/.tick-tooling/scripts/ci/nightly_next_precheck_scan.py"', request['run'])

        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            remote, ws, store = base / 'repo', base / 'work', base / 'cmux.git'
            remote.mkdir()
            ws.mkdir()
            env = dict(PATH=f"{tmp}:{os.environ['PATH']}", HOME=tmp, GIT_CONFIG_NOSYSTEM='1',
                       GIT_ALLOW_PROTOCOL='file', GIT_CONFIG_COUNT='2', GIT_CONFIG_KEY_0='maintenance.auto',
                       GIT_CONFIG_VALUE_0='false', GIT_CONFIG_KEY_1=f'url.{remote.as_uri()}.insteadOf',
                       GIT_CONFIG_VALUE_1='https://github.com/example/repo', GITHUB_REPOSITORY='example/repo',
                       GITHUB_WORKSPACE=str(ws), GLAEDA_GIT_MIRROR_DIR=tmp, GITHUB_OUTPUT=str(base / 'out'),
                       WANT='', WINDOW_MINUTES='10', CADENCE_MINUTES='10', NIGHTLY_NEXT_SLOTS='3', HOLD_ONLY='')
            gh = base / 'gh'
            gh.write_text("""#!/bin/sh
case "$*" in
  "workflow run "*) echo "$*" >> "$HOME/dispatches" ;;
  *git/ref/heads/nightly-next) echo '{"object":{"sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}' ;;
  *) echo '{"workflow_runs":[]}' ;;
esac
""")
            gh.chmod(0o755)

            def git(*args, cwd=remote):
                return subprocess.check_output(['git', '-c', 'user.name=test', '-c', 'user.email=t@example.org',
                                                *args], cwd=cwd, env=env, text=True).strip()

            def run(step, cwd=ws, **extra):
                # A host's real mirror is never a fixture input.
                body = step['run'].replace('/var/lib/cmux-git/', str(base / 'missing') + '/')
                (base / 'out').write_text('')
                subprocess.run(['bash', '-eo', 'pipefail', '-c', body], env={**env, **extra}, cwd=cwd,
                               check=True, capture_output=True, timeout=15)
                return dict(line.split('=', 1) for line in (base / 'out').read_text().splitlines())

            git('init', '-q', '-b', 'feat-cmux-next')
            tools = remote / 'scripts/ci'
            tools.mkdir(parents=True)
            for name in ('nightly_next_rolling', 'nightly_next_feed_watch', 'nightly_fast_pass',
                         'nightly_next_train_dispatch', 'nightly_next_fill_idle', 'github_api', 'job_deadline'):
                shutil.copy(ROOT / f'scripts/ci/{name}.py', tools)
            (remote / '.github').mkdir()
            shutil.copy(ROOT / '.github/release-surface.txt', remote / '.github')
            git('add', '.')
            git('commit', '-qm', 'tooling')
            env['TOOLS_SHA'] = git('rev-parse', 'HEAD')
            git('branch', 'nightly-next')
            self.assertEqual(run(mirror), {})  # no ready mirror uses the original checkout pair
            git('clone', '-q', '--bare', '--no-local', str(remote), str(store))
            (store / 'glaeda-verified').touch()
            history = ws / materialize['working-directory']
            self.assertEqual(run(mirror)['served'], 'true')
            self.assertEqual(run(rolling, history)['go'], 'false')  # already promoted
            self.assertFalse((history / 'scripts').exists())

            train = next(s for s in steps if s.get('name') == 'Start the nightly-next train')
            self.assertEqual(train['if'], "vars.NIGHTLY_NEXT_TRAIN == 'on'")
            run(train, MODE='drive')
            self.assertIn('workflow run nightly-next-train.yml', (base / 'dispatches').read_text())
            self.assertFalse((history / 'scripts').exists())

            # The last promotion is in the mirror. The request walk only deepens
            # when that object is absent, so the path to it must stay intact.
            old_tip = env['TOOLS_SHA']
            tree = git('rev-parse', 'HEAD^{tree}')
            for _ in range(183):
                old_tip = git('commit-tree', tree, '-p', old_tip, '-m', 'backlog')
            git('update-ref', 'HEAD', old_tip)
            git('fetch', '-q', str(remote), 'HEAD:refs/heads/feat-cmux-next', cwd=store)
            (remote / 'fix.swift').write_text('let answer = 42\n')
            git('add', '.')
            git('commit', '-qm', 'new tip outside the mirror')
            tip = git('rev-parse', 'HEAD')
            self.assertEqual(run(mirror), {'sha': tip, 'served': 'true'})
            self.assertEqual(git('rev-parse', 'HEAD', cwd=history), tip)
            self.assertEqual(git('rev-list', '--count', '--ancestry-path',
                                 env['TOOLS_SHA'] + '..HEAD', cwd=history), '184')
            self.assertEqual(git('diff', '--numstat', 'HEAD^', 'HEAD', cwd=history), '1\t0\tfix.swift')
            self.assertFalse((history / 'fix.swift').exists())
            self.assertEqual(run(rolling, history)['go'], 'true')
            git('commit', '--allow-empty', '-qm', 'advance while deciding')
            run(materialize, history, TICK_SOURCE_SHA=tip)
            self.assertEqual((history / 'fix.swift').read_text(), 'let answer = 42\n')
            self.assertEqual(git('rev-parse', 'HEAD', cwd=history), tip)
            self.assertEqual(git('rev-parse', 'HEAD', cwd=ws / '.tick-tooling'), env['TOOLS_SHA'])
            self.assertEqual(git('rev-parse', 'HEAD', cwd=store), old_tip)
            fill = next(s for s in steps if 'parallel candidate' in s.get('name', ''))
            self.assertIn("steps.request.outputs.requested != 'true'", fill['if'])
            self.assertIn("steps.request.outcome == 'success'", fill['if'])
            run(fill, FILL_SPACING_MINUTES='5', FILL_MAX_PER_SHA='4')
            self.assertIn('nightly_next_loop_retry=2', (base / 'dispatches').read_text())

            # A failed incremental fetch still pins the ordinary action and retry,
            # even when the moving branch has advanced in the meantime.
            with self.assertRaises(subprocess.CalledProcessError):
                run(mirror, WANT=tip, GIT_ALLOW_PROTOCOL='none')
            self.assertEqual((base / 'out').read_text(), f'sha={tip}\n')
            self.assertFalse(history.exists())

    def test_the_sparse_tooling_holds_every_path_the_workflow_uses(self):
        used = set(re.findall(r'\.tick-tooling/([^/\s"\']+)/', self.text))
        for name in ('request', 'unstick'):
            for step in self.jobs[name]['steps']:
                if step.get('working-directory') == '.tick-tooling':
                    used.update(re.findall(r'(?:^|\s)(?:bash|python3)(?:\s+-\S+)*\s+([^/\s"]+)/', step['run']))
        self.assertTrue(used)
        self.assertLessEqual(used, {'scripts', '.github'})


if __name__ == '__main__':
    unittest.main()
