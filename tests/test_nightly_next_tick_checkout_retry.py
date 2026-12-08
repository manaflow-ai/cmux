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
import re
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
        self.assertIn('git -C "$ws" update-ref --no-deref HEAD "$sha"', request)
        self.assertIn('git -C "$tool_dir" sparse-checkout set --cone scripts .github', request)
        self.assertRegex(request, r'git -C "\$tool_dir" [^\n]*checkout [^\n]*"\$TOOLS_SHA"')
        self.assertNotRegex(request, r'(?m)^[^#\n]*checkout [^\n]*"\$sha"')
        unstick = next(s for s in self.jobs['unstick']['steps'] if s.get('id') == 'mirror')['run']
        self.assertIn('sparse-checkout set --cone scripts .github', unstick)

    def test_the_mirror_writes_the_pinned_source_only_after_admission(self):
        steps = self.jobs['request']['steps']
        by_id = {step['id']: step for step in steps if 'id' in step}
        rolling = by_id['rolling']
        materialize = by_id['mirror-source']
        fallback = by_id['mirror-source-fallback']
        retry = next(step for step in steps if step.get('if') == "steps.mirror-source-fallback.outcome == 'failure'")
        request = by_id['request']
        order = (rolling, materialize, fallback, retry, request)
        self.assertEqual(sorted(order, key=steps.index), list(order))
        self.assertEqual(materialize['if'], request['if'] + " && steps.mirror.outputs.served == 'true'")
        self.assertTrue(materialize['continue-on-error'])
        self.assertLessEqual(materialize['timeout-minutes'], 6)
        self.assertEqual(materialize['env']['TICK_SOURCE_SHA'], '${{ steps.mirror.outputs.sha }}')
        self.assertIn('checkout -q --force --detach "$TICK_SOURCE_SHA"', materialize['run'])
        self.assertEqual(fallback['if'], "steps.mirror-source.outcome == 'failure'")
        self.assertEqual(fallback['with']['ref'], '${{ steps.mirror.outputs.sha }}')
        self.assertEqual(fallback['with']['path'], '.tick-source')
        self.assertEqual(request['env']['TICK_SOURCE_FROM_FALLBACK'], "${{ steps.mirror-source.outcome == 'failure' && '1' || '0' }}")
        body = request['run']
        self.assertLess(body.index('tick_tooling="$PWD/.tick-tooling"'), body.index('cd .tick-source'))
        self.assertIn('"${tick_tooling}/scripts/ci/nightly_next_precheck_scan.py"', body)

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
