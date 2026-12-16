"""Pure AST evaluator for GitHub Actions expressions (no workflow-directory reads).

Extracted from tests/test_nightly_trusted_routing.py so tests that only evaluate parsed
expressions do not transitively inherit a full .github/workflows/ glob in focused test selection.
"""
from __future__ import annotations

import json
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
from gha_expression_parser import parse_expression  # noqa: E402,F401


DEFAULT_POOL_MEMBERS = {
    'linux_2': 'blacksmith-2vcpu-ubuntu-2404',
    'linux_4': 'blacksmith-4vcpu-ubuntu-2404',
    'linux_8': 'blacksmith-8vcpu-ubuntu-2404',
    'linux_16': 'blacksmith-16vcpu-ubuntu-2404',
    'linux_32': 'blacksmith-32vcpu-ubuntu-2404',
    'macos_15': 'blacksmith-6vcpu-macos-15',
    'macos_26': 'blacksmith-6vcpu-macos-26',
    'macos_26_large': 'blacksmith-12vcpu-macos-26',
}


def evaluate(node, context):
    kind = node[0]
    if kind in ('and', 'or'):
        value = None
        for child in node[1]:
            value = evaluate(child, context)
            if bool(value) == (kind == 'or'):
                return value
        return value
    if kind == 'literal':
        value = node[1]
        if value.startswith("'"):
            return value[1:-1].replace("''", "'")
        return {'true': True, 'false': False, 'null': None}.get(value, value)
    if kind == 'ref':
        return context.get(node[1], '')
    if kind == 'pool':
        # Resolve the same declared pool members as runs_on_labels.py. A test
        # may provide RUNNER_POOLS JSON to exercise a reconciled member; when
        # it does not, use the declaration's first member as the stable
        # fixture value.
        configured = context.get('vars.RUNNER_POOLS', '')
        try:
            pools = json.loads(configured) if configured else {}
        except (TypeError, json.JSONDecodeError):
            pools = {}
        if isinstance(pools, dict) and isinstance(pools.get(node[1]), str):
            return pools[node[1]]
        declaration = json.loads((ROOT / '.github/runners.json').read_text())
        members = declaration.get('pools', {}).get(node[1], {}).get('members', [])
        return members[0] if members else ''
    if kind == 'cmp':
        left, right = (str(evaluate(arg, context)).lower() for arg in node[2:])
        if node[1] in ('>', '<', '>=', '<='):
            left, right = float(left or 0), float(right or 0)
            return {'>': left > right, '<': left < right, '>=': left >= right, '<=': left <= right}[node[1]]
        return (left == right) == (node[1] == '==')
    if kind == 'not':
        return not evaluate(node[1], context)
    if kind == 'call':
        args = [evaluate(arg, context) for arg in node[2]]
        if node[1].lower() == 'startswith':
            return str(args[0]).lower().startswith(str(args[1]).lower())
        if node[1].lower() == 'endswith':
            return str(args[0]).lower().endswith(str(args[1]).lower())
        if node[1].lower() == 'format':
            return args[0].format(*args[1:])
        if node[1].lower() == 'fromjson':
            try:
                return json.loads(args[0])
            except (TypeError, json.JSONDecodeError):
                return {}
        if node[1].lower() == 'contains':
            return str(args[1]).lower() in str(args[0]).lower()
        # Status functions read the run's state from the context (`job.status`: success, failure or cancelled).
        if node[1].lower() == 'cancelled':
            return context.get('job.status', 'success') == 'cancelled'
        if node[1].lower() == 'success':
            return context.get('job.status', 'success') == 'success'
        if node[1].lower() == 'failure':
            return context.get('job.status', 'success') == 'failure'
        if node[1].lower() == 'always':
            return True
    if kind == 'prop':
        value = evaluate(node[1], context)
        return value.get(node[2], DEFAULT_POOL_MEMBERS.get(node[2], '')) if isinstance(value, dict) else DEFAULT_POOL_MEMBERS.get(node[2], '')
    raise ValueError(node)

