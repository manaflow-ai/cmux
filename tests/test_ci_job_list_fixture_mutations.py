#!/usr/bin/env python3
"""Every job-list fixture goes red under the pre-fix matcher and stays green under tests/workflow_jobs.py.

A hand-kept CI job list is either derived from the workflows or guarded by a test that fails on any job with the
list's trait that the list doesn't classify; each guard carries a fixture that adds such a job to the whole
workflow tree and expects to be named. A fixture only proves something if it would have caught the miss the
shared reader fixed. This test swaps the pre-fix reader into workflow_jobs (PreFixReader) and runs each fixture
twice: with the current reader it must pass, with the pre-fix one it must fail.

The pre-fix reader:
- secrets: the `"secrets." in text` substring check, as names: `secrets.NAME` only, case-sensitive; no
  `secrets['X']`, `secrets["X"]`, `SECRETS.x`, `toJSON(secrets)` or `secrets: inherit`.
- jobs: the header regex `\\n  ([A-Za-z0-9_-]+):\\n`, which misses `  name: # comment` and folds that job into the
  one before it.
- documents: yaml.safe_load, which keeps the last of two jobs with one id.
- environments: the literal `environment:` (or its `name:`); a matrix value or an expression counts as no release
  environment.
- runs-on: the raw string, one cell; `${{ matrix.runner }}` is not expanded.
- environment names: compared as written (`Release` is not `release`).
- check names: the `name:` as written (`${{ 'X' }}` is not `X`).
- a reusable workflow's `inputs.X`: unread; no caller's `with:` is traced.
- a job's secrets: its own mapping only; the workflow-level `env:` it inherits is not read.

One list's fix changed no reader: signing_runner.SIGNING_JOBS' cap classification (tests/test_ci_signing_owned_mac.py)
reads the owned pick with the same dotted() and NEEDS_OUTPUT it had before; what was missing was the classification
itself. Its pre-fix is that guard switched off (PRE_FIX_GUARDS: owned_pick_reads finds nothing), and its fixture must
go red with it, so the fixture is shown to need the guard.

The first 22 fixtures: 11 from the nightly, signing and routing groups (tests/test_nightly_trusted_routing.py,
tests/test_nightly_sign_runner.py, tests/test_seed_derived_data.py, tests/test_ci_signing_owned_mac.py,
tests/test_ci_signing_keychain_is_deleted_before_bundle_code.py's GATED_SECRET_JOBS,
the retired tests/test_ci_fork_runner_routing.py, tests/test_publish_app_token_workflow.py) and the four keychain lists
(KeychainListFixtures below), and six for the readers' last gaps, one or more per field the resolve step reads: runs-on
(a matrix Linux control with issues: write, a matrix Mac job calling notarytool), env (a secret in the workflow-level
env), environment (a release environment in another case, for the release and App-token lists) and name (a required
check named by an expression, and a runner passed to a reusable workflow's input from the caller's matrix, in
bracket form). Secrets are the bracket, case and toJSON fixtures above. This branch merges the three list branches, so every module is importable here.

Five more (ResolverGaps) close the fail-opens review found after that (a sixth, the keychain rule on a signing
matrix's Linux leg, went with that rule: keychain guard rule 7, #53754): a fromJSON matrix (a literal one read cell by cell, in the expression or in
the output a sibling step echoes; a computed one fails unless workflow_jobs.UNRESOLVED_MATRICES names why, where
guards used to fall back to the raw string), a job copy that dropped the workflow env (copy_job), and a
`secrets: inherit` call followed into the workflow it calls (or named when it cannot be). Where the fix is one new
reader, PRE_FIX_ONLY swaps back only that reader, so the fixture is shown to need exactly that fix. One more: a
keychain-making script only named as text (a step name, a comment, an env value) makes no keychain: 26 fixtures.
Two more (Codex, #40846 F2): a release-signer script, or `signing-keychain.sh create`, only named as text (a comment,
an echo or printf, a quoted string, a heredoc body) is no invocation; both read through the keychain guard's one
invocation detector (must_run()): 31 fixtures.

The SIGNING_JOBS cap fixture has no pre-fix reader to swap in: its fix added the classification and changed no
reader (the owned pick is read with the same dotted() and NEEDS_OUTPUT as before), so its only pre-fix is the guard
switched off. tests/test_ci_guards_read_through_workflow_jobs.py keeps every guard on these readers.
"""

from __future__ import annotations

import copy
import functools
import importlib
import json
import multiprocessing
import os
import re
import sys
import threading
import unittest
from collections.abc import Mapping
from contextlib import ExitStack
from pathlib import Path
from typing import Any
from unittest import mock

import yaml

TESTS = Path(__file__).resolve().parent
ROOT = TESTS.parent
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
sys.path.insert(0, str(TESTS))

import workflow_jobs  # noqa: E402
# Every test module a fixture runs or patches, imported by literal name: tests/test_script_module_loads.py reads
# these to keep one module object per file, and the tables below look them up in sys.modules.
import test_ci_signing_keychain_is_deleted_before_bundle_code  # noqa: E402,F401
import test_ci_signing_owned_mac  # noqa: E402,F401
import test_nightly_sign_runner  # noqa: E402,F401
import test_nightly_trusted_routing  # noqa: E402,F401
import test_publish_app_token_workflow  # noqa: E402,F401
import test_seed_derived_data  # noqa: E402,F401

KEYCHAIN = "test_ci_signing_keychain_is_deleted_before_bundle_code"
# The runs-on as written (workflow_jobs.runs_on, never patched): the pre-fix reader read it so.
_RAW_RUNS_ON = workflow_jobs.runs_on


_ORIG_SAFE_LOAD = yaml.safe_load
_CSafeLoader = getattr(yaml, "CSafeLoader", None)


def _clone_yaml_graph(value: Any, memo: dict[int, Any] | None = None) -> Any:
    """Fast graph-preserving clone for YAML trees and workflow_jobs.Job instances."""
    t = type(value)
    if t is str or t is int or t is bool or value is None or t is float:
        return value
    if memo is None:
        memo = {}
    obj_id = id(value)
    existing = memo.get(obj_id)
    if existing is not None:
        return existing
    if t is dict:
        out: dict[Any, Any] = {}
        memo[obj_id] = out
        for k, v in value.items():
            out[k] = _clone_yaml_graph(v, memo)
        return out
    if t is list:
        out_list: list[Any] = []
        memo[obj_id] = out_list
        out_list.extend(_clone_yaml_graph(v, memo) for v in value)
        return out_list
    if t is workflow_jobs.Job:
        out_job = workflow_jobs.Job.__new__(workflow_jobs.Job)
        memo[obj_id] = out_job
        for k, v in value.items():
            out_job[k] = _clone_yaml_graph(v, memo)
        out_job.inherited_env = _clone_yaml_graph(value.inherited_env, memo)
        out_job.document = _clone_yaml_graph(value.document, memo)
        return out_job
    out_other = copy.deepcopy(value, memo)
    memo[obj_id] = out_other
    return out_other


@functools.lru_cache(maxsize=8192)
def _prefixed_yaml(text: str) -> Any:
    # Keep the historical loader semantics; reuse libyaml CSafeLoader when safe_load is unpatched.
    # Callers always clone the result, so one fixture cannot mutate another.
    if yaml.safe_load is _ORIG_SAFE_LOAD and _CSafeLoader is not None:
        return yaml.load(text, Loader=_CSafeLoader)
    return yaml.safe_load(text)


@functools.lru_cache(maxsize=2048)
def _prefixed_job_map(text: str, header: re.Pattern[str]) -> dict[str, dict[str, Any]]:
    """Exact-source historical job map; independent per-job aliases, private until copied."""
    start = text.find("\njobs:\n")
    body = text[start + len("\njobs:"):] if start >= 0 else text
    heads = list(header.finditer(body))
    found: dict[str, dict[str, Any]] = {}
    for index, head in enumerate(heads):
        end = heads[index + 1].start() if index + 1 < len(heads) else len(body)
        # A line indented less than a job's keys (a header the regex missed) is dropped, so that job's keys
        # land in the job before it, as they did.
        lines = [line[4:] if line.startswith("    ") else "" for line in body[head.end() - 1:end].splitlines()]
        try:
            parsed = _clone_yaml_graph(_prefixed_yaml("\n".join(lines)))
        except yaml.YAMLError:
            parsed = {}
        found[head.group(1)] = parsed if isinstance(parsed, dict) else {}
    return found


class PreFixReader:
    """The readers the guards used before tests/workflow_jobs.py, patched into that module."""

    SECRET = re.compile(r"secrets\.([A-Za-z_][A-Za-z0-9_]*)")
    HEADER = re.compile(r"\n  ([A-Za-z0-9_-]+):\n")

    @classmethod
    def secret_names(cls, value: Any) -> set[str]:
        return {name for text in workflow_jobs.strings(value) for name in cls.SECRET.findall(text)}

    @staticmethod
    def document(source: str | Path) -> dict[str, Any]:
        text = source.read_text(encoding="utf-8") if isinstance(source, Path) else source
        return _clone_yaml_graph(_prefixed_yaml(text))

    @classmethod
    def jobs(cls, source: str | Path | Mapping[str, Any]) -> dict[str, dict[str, Any]]:
        if isinstance(source, Mapping):
            return dict(source.get("jobs") or {})
        text = source.read_text(encoding="utf-8") if isinstance(source, Path) else source
        return _clone_yaml_graph(_prefixed_job_map(text, cls.HEADER))

    @staticmethod
    def runs_on_cells(job: Mapping[str, Any], *_: Any) -> list[str] | None:
        raw = _RAW_RUNS_ON(job)  # the runs-on as written, matrix unexpanded: what the pre-fix guards read
        return [raw] if raw else []

    @staticmethod
    def runs_on_values(job: Mapping[str, Any], *_: Any) -> tuple[set[str], set[str]]:
        raw = _RAW_RUNS_ON(job)
        return set(), ({raw} if raw else set())

    @staticmethod
    def inheriting(document: Mapping[str, Any]) -> dict[str, Any]:
        return dict(document)

    @staticmethod
    def name_values(job: Mapping[str, Any], job_id: str, *_: Any) -> tuple[set[str], set[str]]:
        return {str(job.get("name", job_id))}, set()

    @staticmethod
    def environment_values(job: Mapping[str, Any], *_: Any) -> tuple[set[str], set[str]]:
        env = job.get("environment")
        if isinstance(env, Mapping):
            env = env.get("name")
        if not isinstance(env, str) or not env or "${{" in env:
            return set(), set()
        return {env.strip()}, set()

    @classmethod
    def patched(cls) -> ExitStack:
        stack = ExitStack()
        for name in ("secret_names", "document", "jobs", "environment_values", "runs_on_cells", "inheriting",
                     "name_values", "runs_on_values"):
            stack.enter_context(mock.patch.object(workflow_jobs, name, getattr(cls, name)))
        return stack


_CURRENT_DOCUMENT = workflow_jobs.document
_CURRENT_INHERITING = workflow_jobs.inheriting


@functools.lru_cache(maxsize=2048)
def _current_document(text: str) -> dict:
    return workflow_jobs.document(text)


def _fixture_document(path: Path) -> dict:
    # A fresh suite runs each fixture. Never answer a patched reader with a current parse.
    if workflow_jobs.document is not _CURRENT_DOCUMENT or workflow_jobs.inheriting is not _CURRENT_INHERITING:
        return workflow_jobs.document(path)
    # Copy the whole graph together so Job.document and inherited_env point into this fixture.
    return _clone_yaml_graph(_current_document(path.read_text(encoding="utf-8")))


def _documents() -> dict[str, dict]:
    return {path.name: _fixture_document(path) for path in sorted((ROOT / ".github/workflows").glob("*.y*ml"))}


class KeychainListFixtures(unittest.TestCase):
    """The four keychain lists' fixtures (tests/test_ci_signing_keychain_is_deleted_before_bundle_code.py), and
    GATED_SECRET_JOBS', which that file runs only from main()."""

    @classmethod
    def setUpClass(cls) -> None:
        cls.guard = sys.modules[KEYCHAIN]
        cls.documents = _documents()

    def test_step_level_only(self) -> None:
        self.assertEqual(self.guard.step_level_fixture_failures(self.documents), [])

    def test_inline_developer_id_keychains(self) -> None:
        self.assertEqual(self.guard.inline_keychain_fixture_failures(self.documents), [])

    def test_script_made_keychains(self) -> None:
        self.assertEqual(self.guard.script_made_fixture_failures(self.documents), [])

    def test_script_made_keychains_need_an_invocation(self) -> None:
        """The same fixtures, for the text-only mentions: the pre-fix trait searched the whole job's text."""
        self.assertEqual(self.guard.script_made_fixture_failures(self.documents), [])

    def test_release_pool_signers(self) -> None:
        self.assertEqual(self.guard.release_pool_signer_fixture_failures(self.documents), [])

    def test_release_pool_signers_need_an_invocation(self) -> None:
        """A release-signer path in a comment, echo, printf, quoted string or heredoc body signs nothing."""
        self.assertEqual(self.guard.release_pool_signer_mention_fixture_failures(self.documents), [])

    def test_managed_keychains_need_an_invocation(self) -> None:
        """`signing-keychain.sh create` in a comment, echo or heredoc body makes no keychain."""
        self.assertEqual(self.guard.managed_keychain_mention_fixture_failures(self.documents), [])

    def test_gated_secret_jobs(self) -> None:
        self.assertEqual(self.guard.gated_secret_fixture_failures(self.documents), [])

    def test_the_lists_hold_against_the_workflows(self) -> None:
        failures: list[str] = []
        self.guard.check_keychain_lists(self.documents, failures)
        self.assertEqual(failures, [])


class ReusableInputTracing(unittest.TestCase):
    """A reusable workflow's `inputs.X` is its callers' `with: X:` values (workflow_jobs.Workflows), read in the
    caller job with its own matrix expanded per cell, at any call depth; bracket and dot forms are one reference.
    Built on every workflow document plus the fixture workflows. Codex's two repros on #40799 are the first two."""

    CALLEE = {"on": {"workflow_call": {"inputs": {"runner": {"type": "string"}}}},
              "jobs": {"build": {"runs-on": "${{ inputs.runner }}", "steps": [{"run": "true"}]}}}

    @classmethod
    def setUpClass(cls) -> None:
        cls.documents = _documents()

    def _tree(self, caller_job: dict, callee: dict | None = None, **more: dict) -> workflow_jobs.Workflows:
        caller = {"on": "push", "jobs": {"call": workflow_jobs.copy_job({"uses": "./.github/workflows/callee-fixture.yml"}, caller_job)}}
        return workflow_jobs.Workflows({**self.documents, "caller-fixture.yml": caller,
                                        "callee-fixture.yml": callee or self.CALLEE, **more})

    def _callee_runs_on(self, tree: workflow_jobs.Workflows, callee: dict | None = None) -> tuple[set[str], set[str]]:
        job = (callee or self.CALLEE)["jobs"]["build"]
        return workflow_jobs.runs_on_values(job, "callee-fixture.yml", tree)

    def test_a_caller_matrix_runner_passed_as_an_input_resolves_to_what_it_reads(self) -> None:
        tree = self._tree({"strategy": {"matrix": {"runner": ["${{ vars.NEW_X }}"]}},
                           "with": {"runner": "${{ matrix.runner }}"}})
        self.assertEqual(self._callee_runs_on(tree), (set(), {"vars.NEW_X"}))
        self.assertEqual(workflow_jobs.runs_on_cells(self.CALLEE["jobs"]["build"], "callee-fixture.yml", tree),
                         ["${{ vars.NEW_X }}"])

    def test_the_bracket_forms_of_matrix_and_inputs_resolve_the_same(self) -> None:
        callee = {**self.CALLEE, "jobs": {"build": {"runs-on": "${{ inputs['runner'] }}", "steps": [{"run": "true"}]}}}
        tree = self._tree({"strategy": {"matrix": {"runner": ["${{ vars['NEW_X'] }}", "ubuntu-24.04"]}},
                           "with": {"runner": "${{ matrix['runner'] }}"}}, callee)
        self.assertEqual(self._callee_runs_on(tree, callee), ({"ubuntu-24.04"}, {"vars.NEW_X"}))

    def test_an_input_passed_on_through_a_second_call_resolves_at_the_first_caller(self) -> None:
        middle = {"on": {"workflow_call": {"inputs": {"runner": {"type": "string"}}}},
                  "jobs": {"call": {"uses": "./.github/workflows/callee-fixture.yml",
                                    "with": {"runner": "${{ inputs.runner }}"}}}}
        top = {"on": "push", "jobs": {"call": {"uses": "./.github/workflows/middle-fixture.yml",
                                               "with": {"runner": "${{ github.ref == 'refs/heads/main' && 'macos-26' || vars.Y }}"}}}}
        tree = workflow_jobs.Workflows({**self.documents, "callee-fixture.yml": self.CALLEE,
                                        "middle-fixture.yml": middle, "top-fixture.yml": top})
        self.assertEqual(self._callee_runs_on(tree), ({"macos-26"}, {"vars.Y"}))

    def test_an_input_nothing_passes_stays_unresolved(self) -> None:
        tree = workflow_jobs.Workflows({**self.documents, "callee-fixture.yml": self.CALLEE})
        self.assertEqual(self._callee_runs_on(tree), (set(), {"inputs.runner"}))
        cycle = {"on": {"workflow_call": {"inputs": {"runner": {"type": "string"}}}},
                 "jobs": {"build": {"runs-on": "${{ inputs.runner }}"},
                          "call": {"uses": "./.github/workflows/cycle-fixture.yml", "with": {"runner": "${{ inputs.runner }}"}}}}
        tree = workflow_jobs.Workflows({**self.documents, "cycle-fixture.yml": cycle})
        self.assertEqual(workflow_jobs.runs_on_values(cycle["jobs"]["build"], "cycle-fixture.yml", tree),
                         (set(), {"inputs.runner"}))


class EffectiveEnv(unittest.TestCase):
    """effective_env merges as #40829's copy does (workflow, then job, then step, inner wins); repo_path reads
    the workspace forms as the repo root."""

    def test_the_inner_env_wins_a_key(self) -> None:
        doc, job, step = {"env": {"A": "1", "P": "w"}}, {"env": {"P": "${{ github.workspace }}/scripts/ci"}}, {"env": {"A": "2"}}
        self.assertEqual(workflow_jobs.effective_env(doc, job, step),
                         {"A": "2", "P": "${{ github.workspace }}/scripts/ci"})
        self.assertEqual(workflow_jobs.effective_env(doc, job), {"A": "1", "P": "${{ github.workspace }}/scripts/ci"})

    def test_the_workspace_forms_are_the_repo_root(self) -> None:
        for value in ("${{ github.workspace }}", "$GITHUB_WORKSPACE", "${GITHUB_WORKSPACE}/"):
            self.assertEqual(workflow_jobs.repo_path(value), ".", value)
        self.assertEqual(workflow_jobs.repo_path("${{ github.workspace }}/scripts/ci"), "scripts/ci")
        for value in ("/opt/x", "$HOME/x", "${{ env.X }}", "$GITHUB_WORKSPACEX"):
            self.assertIsNone(workflow_jobs.repo_path(value), value)


class ResolverGaps(unittest.TestCase):
    """The fail-opens the resolve step closed after review, one guard fixture each (rows in FIXTURES): a fromJSON
    matrix (the raw runs-on read's keychain fixture went with keychain rule 4, #53754) (read as the
    raw string, or skipped), a job copy that dropped the workflow env, and a `secrets: inherit` nothing followed."""

    @classmethod
    def setUpClass(cls) -> None:
        cls.documents = _documents()
        cls.keychain = sys.modules[KEYCHAIN]
        cls.routing = importlib.import_module("test_nightly_trusted_routing")
        cls.overflow = importlib.import_module("test_ci_overflow_pick_reads_pool")

    def _control_doc(self, matrix: str, producer: dict | None = None) -> dict:
        doc = copy.deepcopy(self.routing.DOC)
        if producer is not None:
            doc["jobs"]["json-plan-fixture"] = producer
        doc["jobs"]["json-control-fixture-nightly"] = {
            "runs-on": "${{ matrix.runner }}", "strategy": {"matrix": matrix},
            "needs": ["json-plan-fixture"] if producer is not None else [],
            "permissions": {"issues": "write"}, "steps": [{"run": "true"}]}
        return doc

    @staticmethod
    def _literal(runners: list[str]) -> str:
        return "${{ fromJSON('" + json.dumps({"runner": runners}).replace("'", "''") + "') }}"

    @staticmethod
    def _producer(runners: list[str]) -> dict:
        text = json.dumps({"runner": runners})
        return {"runs-on": "macos-26", "outputs": {"matrix": "${{ steps.plan.outputs.matrix }}"},
                "steps": [{"id": "plan", "run": f"echo 'matrix={text}' >> \"$GITHUB_OUTPUT\""}]}

    def test_a_control_whose_matrix_is_literal_json_is_checked_per_cell(self) -> None:
        """A `fromJSON` matrix of a literal, in the expression or in the output a sibling step echoes, is read cell
        by cell: a Blacksmith leg of a credentialed control fails on its route, not as a matrix nothing resolves."""
        for form, doc in (
                ("literal", self._control_doc(self._literal(["blacksmith-4vcpu-ubuntu-2404"]))),
                ("needs output", self._control_doc("${{ fromJSON(needs.json-plan-fixture.outputs.matrix) }}",
                                                   self._producer(["blacksmith-4vcpu-ubuntu-2404"])))):
            with self.subTest(form=form):
                self.assertEqual(self.routing.control_route_failures(doc).get("json-control-fixture-nightly"),
                                 "runs-on reads blacksmith")

    def test_a_literal_json_matrix_control_on_the_nightly_pool_stays_green(self) -> None:
        pool = self.routing.runs_on_text(self.routing.DOC["jobs"]["decide"], "decide")
        doc = self._control_doc(self._literal([pool]))
        self.assertIn("json-control-fixture-nightly", self.routing.credentialed_control_jobs(doc))
        self.assertEqual(self.routing.control_route_failures(doc), {})

    def test_an_unaudited_matrix_nothing_resolves_fails_the_size_guard(self) -> None:
        """A computed fromJSON matrix fails an all-workflow guard unless UNRESOLVED_MATRICES names why; the guard
        read the runs-on as written before, where `${{ matrix.runner }}` picks no size and passed."""
        job = {"runs-on": "${{ matrix.runner }}", "needs": "plan",
               "strategy": {"matrix": "${{ fromJSON(needs.plan.outputs.matrix) }}"}, "steps": [{"run": "true"}]}
        with self.assertRaisesRegex(AssertionError, "UNRESOLVED_MATRICES"):
            self.overflow.job_picks_one_size(job, "matrix-fixture.yml", "build")
        self.assertFalse(self.overflow.job_picks_one_size(job, "cmux-next-fast-tier-seed.yml", "seed"))

    def test_a_copied_job_keeps_its_workflow_env_secret(self) -> None:
        """Rule 6 reads each job through inline_step_scripts, a copy: the copy keeps the workflow env the job
        inherits (copy_job), so a release secret set there still makes the job's bundle code a failure."""
        workflow = workflow_jobs.inheriting({
            "on": "push", "env": {"CERT": "${{ secrets.APPLE_CERTIFICATE_BASE64 }}"},
            "jobs": {"copy-env-fixture": {"runs-on": "ubuntu-24.04",
                                          "steps": [{"name": "Smoke", "run": "scripts/ci/smoke-dmg.sh build/x.dmg"}]}}})
        found = self.keychain.step_level_classification({**self.documents, "copy-env-fixture.yml": workflow})
        named = [why for why in found if why.startswith("copy-env-fixture.yml copy-env-fixture:")]
        self.assertTrue(named and all("runs bundle code in a job that holds secrets" in why for why in named), found)

    def test_a_nested_secrets_inherit_is_followed_or_unresolved(self) -> None:
        """`secrets: inherit` hands a called workflow every secret; the resolve step follows the call (and the
        called workflow's own inherited calls) to what is read there, and names a call it cannot follow."""
        callee = {"on": {"workflow_call": {}}, "jobs": {"sign": {"runs-on": "macos-26", "steps": [
            {"run": "sign", "env": {"K": "${{ secrets['NIGHTLY_SPARKLE_PRIVATE_KEY'] }}"}}]}}}
        middle = {"on": {"workflow_call": {}}, "jobs": {"call": {"uses": "./.github/workflows/callee.yml",
                                                                 "secrets": "inherit"}}}
        cycle = {"on": {"workflow_call": {}}, "jobs": {"again": {"uses": "./.github/workflows/cycle.yml",
                                                                 "secrets": "inherit"}}}
        tree = workflow_jobs.Workflows({"middle.yml": middle, "callee.yml": callee, "cycle.yml": cycle})
        top = {"uses": "./.github/workflows/middle.yml", "secrets": "inherit"}
        resolved = workflow_jobs.resolve(top, "call", "top.yml", tree)
        self.assertEqual(resolved.secrets, {workflow_jobs.ALL_SECRETS, "NIGHTLY_SPARKLE_PRIVATE_KEY"})
        self.assertEqual(resolved.secrets_unresolved, set())
        for job, unresolved in (({"uses": "other/repo/.github/workflows/x.yml@v1", "secrets": "inherit"},
                                 {"other/repo/.github/workflows/x.yml@v1"}),
                                ({"uses": "./.github/workflows/cycle.yml", "secrets": "inherit"},
                                 {"./.github/workflows/cycle.yml"})):
            with self.subTest(uses=job["uses"]):
                found = workflow_jobs.resolve(job, "call", "top.yml", tree)
                self.assertEqual(found.secrets_unresolved, unresolved)
                self.assertTrue(found.unresolved)


class MatrixReadsNothingResolves(unittest.TestCase):
    """A matrix read that is not a whole `${{ matrix.KEY }}` is a value nothing resolves, never a known cell (#40784
    review F1): `${{ matrix[inputs.axis] }}` was kept as one literal cell, so every guard that reads runs-on per cell
    saw a label the job never runs on. One row per form; each also checks the dotted twin still resolves, so the row
    is about the form alone. The rows once also ran the keychain guard's rule that a signing job may not pick
    vars.LINUX_RUNNER; that rule is gone (its rule 7, Leo 2026-11-19, #53754), so they assert the resolver only."""

    def _assert_unresolved(self, runs_on: str, key: str = "runner") -> None:
        matrix = {key: ["${{ vars.LINUX_RUNNER }}"], "axis": [key]}
        twin = {"runs-on": "${{ matrix.runner }}", "strategy": {"matrix": {"runner": matrix[key]}}}
        self.assertIsNotNone(workflow_jobs.runs_on_cells(twin), "the dotted twin resolves nothing")
        job = {"runs-on": runs_on, "strategy": {"matrix": matrix}}
        self.assertIsNone(workflow_jobs.runs_on_cells(job), f"{runs_on} read as a known cell")
        self.assertIsNone(workflow_jobs.expand_matrix(job, runs_on))

    def test_a_computed_index(self) -> None:
        self._assert_unresolved("${{ matrix[inputs.axis] }}")

    def test_a_computed_index_with_an_or_default(self) -> None:
        self._assert_unresolved("${{ matrix[inputs.axis] || 'blacksmith-4vcpu-ubuntu-2404' }}")

    def test_a_computed_index_in_format(self) -> None:
        self._assert_unresolved("${{ format('{0}', matrix[inputs.axis]) }}")

    def test_the_whole_matrix_through_fromjson(self) -> None:
        self._assert_unresolved("${{ fromJSON(toJSON(matrix)).runner }}")

    def test_a_literal_index_dotted_cannot_write(self) -> None:
        self._assert_unresolved("${{ matrix['runner label'] }}", key="runner label")

    def test_matrix_as_a_property_name_or_text_is_not_the_context(self) -> None:
        runs_on = "${{ needs.matrix.outputs.runner || 'matrix-runner' }}"
        job = {"runs-on": runs_on, "strategy": {"matrix": {"runner": ["macos-26"]}}}
        self.assertEqual(workflow_jobs.runs_on_cells(job), [runs_on])

    # A string literal may hold `}}`; a regex that ends the expression at the first `}}` cut these short, the
    # matrix read after the cut was plain text, and the cell read as a known label (Codex review of #41768, F1).
    def test_a_brace_format_string_before_a_computed_index(self) -> None:
        self._assert_unresolved("${{ format('{{{0}}}', matrix[inputs.axis]) }}")

    def test_a_closing_brace_literal_before_a_computed_index(self) -> None:
        self._assert_unresolved("${{ '}}' && matrix[inputs.axis] }}")

    def test_an_escaped_quote_before_a_computed_index(self) -> None:
        self._assert_unresolved("${{ format('it''s }} {0}', matrix[inputs.axis]) }}")

    def test_a_matrix_reference_inside_a_string_literal(self) -> None:
        # cmux#41768 follow-up F1: expand_matrix replaced `${{ matrix.note }}` by text, also inside the outer
        # expression's string literal. The value `' }}` then closed the literal and the expression, and
        # matrix[inputs.axis] after it read as plain text, so the cell read as a known label.
        runs_on = "${{ '${{ matrix.note }}' && matrix[inputs.axis] }}"
        matrix = {"runner": ["${{ vars.LINUX_RUNNER }}"], "note": ["' }}"], "axis": ["runner"]}
        job = {"runs-on": runs_on, "strategy": {"matrix": matrix}}
        self.assertIsNone(workflow_jobs.expand_matrix(job, runs_on))
        self.assertIsNone(workflow_jobs.runs_on_cells(job), f"{runs_on} read as a known cell")

    def test_a_whole_matrix_reference_beside_a_literal_that_spells_one(self) -> None:
        # Negative twin: the whole `${{ matrix.runner }}` is replaced; the same text inside another expression's
        # literal stays the literal it is.
        runs_on = "${{ matrix.runner }}-${{ 'x' }}"
        job = {"runs-on": runs_on, "strategy": {"matrix": {"runner": ["macos-26"]}}}
        self.assertEqual(workflow_jobs.expand_matrix(job, runs_on), ["macos-26-${{ 'x' }}"])
        spelled = "${{ matrix.runner }}-${{ '${{ matrix.runner }}' }}"
        job = {"runs-on": spelled, "strategy": {"matrix": {"runner": ["macos-26"]}}}
        self.assertEqual(workflow_jobs.expand_matrix(job, spelled), ["macos-26-${{ '${{ matrix.runner }}' }}"])

    def test_dotted_leaves_string_literals_as_written(self) -> None:
        # dotted() rewrites an index to dot form by text; inside a literal that changes the literal's value.
        self.assertEqual(workflow_jobs.dotted("${{ 'matrix[\"runner\"]' }}"), "${{ 'matrix[\"runner\"]' }}")
        self.assertEqual(workflow_jobs.dotted("${{ matrix['runner'] }}"), "${{ matrix.runner }}")
        self.assertEqual(workflow_jobs.dotted("${{ 'a' && matrix[\"runner\"] }}"), "${{ 'a' && matrix.runner }}")

    def test_an_unterminated_expression(self) -> None:
        for runs_on in ("${{ matrix[inputs.axis]", "${{ format('}}', matrix[inputs.axis])", "macos-26 ${{ vars.X"):
            with self.subTest(runs_on=runs_on):
                self._assert_unresolved(runs_on)

    def test_a_plain_literal_and_a_brace_string_are_known_cells(self) -> None:
        for runs_on in ("macos-26", "${{ format('{{{0}}}', 'macos-26') }}"):
            with self.subTest(runs_on=runs_on):
                job = {"runs-on": runs_on, "strategy": {"matrix": {"runner": ["macos-26"]}}}
                self.assertEqual(workflow_jobs.runs_on_cells(job), [runs_on])

    def test_a_brace_literal_resolves_as_its_value(self) -> None:
        job = {"runs-on": "${{ vars.LINUX_RUNNER || '}}' }}"}
        self.assertEqual(workflow_jobs.runs_on_values(job), ({"}}"}, {"vars.LINUX_RUNNER"}))


class EmbeddedMatrixReads(unittest.TestCase):
    """A dot-form `matrix.KEY` inside a runs-on expression resolves per cell (cmux#73944's macos-matrix-vm picks
    `matrix.i == 0 && needs.runner-preflight.outputs.vm_host_0 || ...`; never_blacksmith read `vm_host_N` without
    a cell). A literal matrix gives the cells; a fromJSON matrix whose key is only compared with literals takes those
    literals plus MATRIX_OTHER, so the fall-through is a cell too. Any other read of such a key stays unresolved."""

    def test_a_literal_matrix_read_inside_an_expression_is_one_cell_per_value(self) -> None:
        runs_on = "${{ matrix.os == 'mac' && 'macos-26' || 'cmux-linux' }}"
        job = {"runs-on": runs_on, "strategy": {"matrix": {"os": ["mac", "linux"]}}}
        self.assertEqual(workflow_jobs.expand_matrix(job, runs_on),
                         ["${{ 'mac' == 'mac' && 'macos-26' || 'cmux-linux' }}",
                          "${{ 'linux' == 'mac' && 'macos-26' || 'cmux-linux' }}"])
        self.assertEqual(workflow_jobs.runs_on_values(job)[0], {"macos-26", "cmux-linux"})

    def test_a_fromjson_key_compared_with_literals_takes_them_and_any_other(self) -> None:
        runs_on = "${{ matrix.i == 0 && needs.a.outputs.h0 || matrix.i == 1 && needs.a.outputs.h1 }}"
        job = {"runs-on": runs_on, "strategy": {"matrix": {"include": "${{ fromJSON(needs.a.outputs.route) }}"}}}
        cells = workflow_jobs.expand_matrix(job, runs_on)
        self.assertEqual(len(cells), 3)
        self.assertTrue(cells[0].startswith("${{ 0 == 0 && "), cells)
        self.assertTrue(cells[1].startswith("${{ 1 == 0 && "), cells)
        self.assertIn(workflow_jobs.MATRIX_OTHER, cells[2])

    def test_a_fromjson_key_read_any_other_way_stays_unresolved(self) -> None:
        job = {"strategy": {"matrix": {"include": "${{ fromJSON(needs.a.outputs.route) }}"}}}
        for runs_on in ("${{ matrix.i == 0 && 'a' || format('x-{0}', matrix.i) }}", "${{ matrix.i }}",
                        "${{ matrix.i.label == 'a' && 'a' || 'b' }}"):
            with self.subTest(runs_on=runs_on):
                self.assertIsNone(workflow_jobs.expand_matrix(workflow_jobs.copy_job(job, {"runs-on": runs_on}), runs_on))


HERE = __name__
# Fixtures whose fix added a guard rather than changed a reader: the guard as it was before (absent), per list.
PRE_FIX_GUARDS = {
    "SIGNING_JOBS (signing_runner)": (("test_ci_signing_owned_mac", "owned_pick_reads", lambda jobs, runs_on: []),),
}


def _matrix_as_written(job: Mapping[str, Any]) -> Mapping[str, Any] | None:
    """The matrix reader before fromJSON literals were read: a mapping as written, else nothing."""
    strategy = job.get("strategy")
    matrix = strategy.get("matrix") if isinstance(strategy, Mapping) else None
    return matrix if isinstance(matrix, Mapping) else None


def _plain_copy(job: Mapping[str, Any], changes: Mapping[str, Any] | None = None) -> dict:
    """A job copy before copy_job: `{**job, **changes}`, a plain dict without the workflow env the job inherits."""
    out = {**job}
    for key, value in (changes or {}).items():
        if value is workflow_jobs.DROP:
            out.pop(key, None)
        else:
            out[key] = value
    return out


# Fixtures whose fix is one reader among the new ones: only that reader is swapped back (the rest stay current), so
# the fixture is shown to need exactly that fix.
PRE_FIX_ONLY = {
    "copy_job (a copied job keeps the workflow env)": (("workflow_jobs", "copy_job", _plain_copy),),
    "fromJSON literal matrix (a control on the nightly pool)": (("workflow_jobs", "_matrix", _matrix_as_written),),
    "SCRIPT_MADE_KEYCHAINS (a mention is no invocation)": (
        (KEYCHAIN, "script_made_keychain", lambda job: next(
            (script for script in sys.modules[KEYCHAIN].KEYCHAIN_MAKING_SCRIPTS if script in json.dumps(job)),
            None)),),
    # Codex, #40846 F2: the pre-fix readers matched the script path anywhere in the step's or the job's text.
    "RELEASE_POOL_SIGNERS (a mention is no invocation)": (
        (KEYCHAIN, "release_pool_signer", lambda job: min(
            {path for step in job.get("steps") or [] if isinstance(step, dict)
             and workflow_jobs.reads_secret(step, "APPLE_CERTIFICATE_BASE64")
             for path in sys.modules[KEYCHAIN].RELEASE_SIGNER_SCRIPT.findall(str(step.get("run", "")))},
            default=None)),),
    "MANAGED_KEYCHAINS (a mention is no invocation)": (
        (KEYCHAIN, "makes_managed_keychain", lambda job: "signing-keychain.sh create" in json.dumps(job)),),
    "secrets: inherit (followed into the called workflow)": (
        ("workflow_jobs", "effective_secrets", lambda job, workflows=None, _seen=frozenset(): (
            workflow_jobs.secret_names(job), set())),),
}
# (list, module, class, the fixture that must name an unlisted job, its listed-and-green twin or None). Where a list
# has a dot-form fixture too (test_a_new_job_with_the_trait_and_no_entry_is_named), the one here is its bracket,
# case or index twin: the dot form is caught by both readers, so it cannot tell them apart.
FIXTURES = (
    ("HOSTED_SECRET_JOBS", "test_nightly_trusted_routing", "NightlyTrustedRouting",
     "test_a_new_secret_job_is_named_until_classified", "test_a_new_secret_job_named_owned_stays_green"),
    ("CREDENTIALED_CONTROL_JOBS", "test_nightly_trusted_routing", "CredentialedControls",
     "test_a_new_credentialed_control_on_a_pool_route_fails",
     "test_a_new_credentialed_control_on_the_nightly_pool_stays_green"),
    ("SIGNING_JOBS, OWNED_ONLY_JOBS, SECRET_JOBS (nightly)", "test_nightly_sign_runner", "Workflow",
     "test_a_new_signing_job_is_checked_without_being_listed",
     "test_a_new_signing_job_on_the_signer_route_stays_green"),
    ("SIGNING_MATERIAL_UNPICKED", "test_nightly_sign_runner", "Workflow",
     "test_every_mac_job_with_signing_material_is_placed_by_a_sign_picker_or_named", None),
    ("SIGNING_NIGHTLY_JOBS", "test_seed_derived_data", "Wiring",
     "test_secret_nightly_jobs_are_derived_and_checked_on_the_owned_lane", None),
    ("GLAEDA_EXCLUSIVE_JOBS", "test_ci_signing_owned_mac", "ClassificationTests",
     "test_an_unlisted_job_reading_its_secret_by_index_or_in_lowercase_is_named",
     "test_a_listed_job_added_to_the_whole_tree_stays_green"),
    ("SIGNING_JOBS (signing_runner)", "test_ci_signing_owned_mac", "ClassificationTests",
     "test_an_unlisted_job_reading_the_owned_pick_and_its_secrets_by_index_is_named", None),
    ("GATED_SECRET_JOBS", HERE, "KeychainListFixtures", "test_gated_secret_jobs", None),
    ("APP_JOBS", "test_publish_app_token_workflow", "WorkflowTests",
     "test_a_new_release_app_job_must_be_classified",
     "test_a_listed_release_app_job_reading_the_key_by_bracket_stays_green"),
    ("CREDENTIALED_CONTROL_JOBS (matrix runner)", "test_nightly_trusted_routing", "CredentialedControls",
     "test_a_credentialed_control_whose_runner_comes_from_its_matrix_fails",
     "test_a_matrix_control_on_the_nightly_pool_stays_green"),
    ("SIGNING_MATERIAL_UNPICKED (matrix runner)", "test_nightly_sign_runner", "Workflow",
     "test_a_mac_job_whose_runner_comes_from_its_matrix_is_named", "test_a_named_matrix_mac_job_stays_green"),
    ("GLAEDA_EXCLUSIVE_JOBS (workflow env)", "test_ci_signing_owned_mac", "ClassificationTests",
     "test_an_unlisted_job_inheriting_a_workflow_env_secret_is_named",
     "test_a_listed_job_inheriting_a_workflow_env_secret_stays_green"),
    ("APP_JOBS (environment case)", "test_publish_app_token_workflow", "WorkflowTests",
     "test_a_release_app_job_whose_environment_differs_in_case_must_be_classified",
     "test_a_listed_release_app_job_in_another_case_stays_green"),
    ("runs-on through a reusable workflow's input (bracket forms)", HERE, "ReusableInputTracing",
     "test_the_bracket_forms_of_matrix_and_inputs_resolve_the_same",
     "test_a_caller_matrix_runner_passed_as_an_input_resolves_to_what_it_reads"),
    ("STEP_LEVEL_ONLY", HERE, "KeychainListFixtures", "test_step_level_only", None),
    ("INLINE_DEVELOPER_ID_KEYCHAINS", HERE, "KeychainListFixtures", "test_inline_developer_id_keychains", None),
    ("SCRIPT_MADE_KEYCHAINS (derived)", HERE, "KeychainListFixtures", "test_script_made_keychains", None),
    ("RELEASE_POOL_SIGNERS (derived)", HERE, "KeychainListFixtures", "test_release_pool_signers", None),
    ("SCRIPT_MADE_KEYCHAINS (a mention is no invocation)", HERE, "KeychainListFixtures",
     "test_script_made_keychains_need_an_invocation", None),
    ("RELEASE_POOL_SIGNERS (a mention is no invocation)", HERE, "KeychainListFixtures",
     "test_release_pool_signers_need_an_invocation", None),
    ("MANAGED_KEYCHAINS (a mention is no invocation)", HERE, "KeychainListFixtures",
     "test_managed_keychains_need_an_invocation", None),
    ("fromJSON literal matrix (a credentialed control)", HERE, "ResolverGaps",
     "test_a_control_whose_matrix_is_literal_json_is_checked_per_cell", None),
    ("fromJSON literal matrix (a control on the nightly pool)", HERE, "ResolverGaps",
     "test_a_literal_json_matrix_control_on_the_nightly_pool_stays_green", None),
    ("fromJSON matrix nothing resolves (no raw fallback)", HERE, "ResolverGaps",
     "test_an_unaudited_matrix_nothing_resolves_fails_the_size_guard", None),
    ("copy_job (a copied job keeps the workflow env)", HERE, "ResolverGaps",
     "test_a_copied_job_keeps_its_workflow_env_secret", None),
    ("secrets: inherit (followed into the called workflow)", HERE, "ResolverGaps",
     "test_a_nested_secrets_inherit_is_followed_or_unresolved", None),
)


def run_fixture(module: str, cls: str, method: str) -> unittest.TestResult:
    case = getattr(sys.modules[module], cls)(method)
    result = unittest.TestResult()
    unittest.TestSuite([case]).run(result)
    return result


def outcome(result: unittest.TestResult) -> str:
    problems = result.errors + result.failures
    if not problems:
        return "green"
    return "red: " + problems[0][1].strip().splitlines()[-1][:300]


def _available_cpus() -> int:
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
        try:
            quota = int(Path("/sys/fs/cgroup/cpu/cpu.cfs_quota_us").read_text(encoding="utf-8").strip())
            period = int(Path("/sys/fs/cgroup/cpu/cpu.cfs_period_us").read_text(encoding="utf-8").strip())
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
        except (OSError, ValueError):
            pass
    return max(1, cpus)


def _run_green_fixture_worker(item: tuple[str, str, str]) -> str:
    module, cls, method = item
    return outcome(run_fixture(module, cls, method))


def _run_red_fixture_worker(item: tuple[str, str, str, str]) -> str:
    label, module, cls, red = item
    with (ExitStack() if label in PRE_FIX_ONLY else PreFixReader.patched()) as stack:
        for owner, name, old in (*PRE_FIX_GUARDS.get(label, ()), *PRE_FIX_ONLY.get(label, ())):
            stack.enter_context(mock.patch.object(sys.modules[owner], name, old))
        return outcome(run_fixture(module, cls, red))


def _can_fork_fixtures(count: int) -> int:
    if (
        count < 4
        or os.environ.get("TEST_CI_JOB_LIST_FIXTURE_MUTATIONS_SERIAL") == "1"
        or threading.active_count() != 1
        or multiprocessing.current_process().daemon
        or "fork" not in multiprocessing.get_all_start_methods()
    ):
        return 1
    return min(count, min(_available_cpus(), 8))


class PreFixMutation(unittest.TestCase):
    def test_there_are_twenty_six_fixtures(self) -> None:
        # 31 until the fork runner routing guard's four went with it (Leo asked to remove that guard, 2026-12-08).
        # 26 since the keychain rule 4 matrix fixture went with the rule (keychain guard rule 7, #53754).
        self.assertEqual(len({row[3] for row in FIXTURES}), 26)
        self.assertLessEqual(set(PRE_FIX_ONLY), {row[0] for row in FIXTURES})

    def test_each_fixture_is_green_with_the_shared_reader(self) -> None:
        items = [
            (label, module, cls, method)
            for label, module, cls, red, green in FIXTURES
            for method in filter(None, (red, green))
        ]
        workers = _can_fork_fixtures(len(items))
        if workers >= 2:
            # Warm unchanged workflow YAML parses once in the parent so every fork worker shares them via COW.
            _documents()
            ctx = multiprocessing.get_context("fork")
            pool = ctx.Pool(processes=workers)
            try:
                outcomes = pool.map(_run_green_fixture_worker, [(m, c, meth) for _, m, c, meth in items], chunksize=1)
            except BaseException:
                pool.terminate()
                pool.join()  # bounded: fork workers run finite unit fixtures
                raise
            else:
                pool.close()
                pool.join()  # bounded: fork workers run finite unit fixtures
            for (label, _, _, method), got in zip(items, outcomes):
                with self.subTest(list=label, fixture=method):
                    self.assertEqual(got, "green")
            return
        for label, module, cls, method in items:
            with self.subTest(list=label, fixture=method):
                self.assertEqual(outcome(run_fixture(module, cls, method)), "green")

    def test_each_fixture_is_red_with_the_pre_fix_reader(self) -> None:
        items = [(label, module, cls, red) for label, module, cls, red, _ in FIXTURES]
        workers = _can_fork_fixtures(len(items))
        if workers >= 2:
            # Warm both current and pre-fix workflow YAML caches once in the parent for COW sharing across workers.
            _documents()
            for wf in sorted((ROOT / ".github/workflows").glob("*.y*ml")):
                wf_text = wf.read_text(encoding="utf-8")
                _prefixed_yaml(wf_text)
                _prefixed_job_map(wf_text, PreFixReader.HEADER)
            ctx = multiprocessing.get_context("fork")
            pool = ctx.Pool(processes=workers)
            try:
                outcomes = pool.map(_run_red_fixture_worker, items, chunksize=1)
            except BaseException:
                pool.terminate()
                pool.join()  # bounded: fork workers run finite unit fixtures
                raise
            else:
                pool.close()
                pool.join()  # bounded: fork workers run finite unit fixtures
            for (label, _, _, red), found in zip(items, outcomes):
                with self.subTest(list=label, fixture=red):
                    print(f"pre-fix reader: {label}: {red}: {found}", file=sys.stderr)
                    self.assertTrue(found.startswith("red"), f"{label}: {red} stays green with the pre-fix reader")
            return
        for label, module, cls, red in items:
            with self.subTest(list=label, fixture=red):
                found = _run_red_fixture_worker((label, module, cls, red))
                print(f"pre-fix reader: {label}: {red}: {found}", file=sys.stderr)
                self.assertTrue(found.startswith("red"), f"{label}: {red} stays green with the pre-fix reader")

    def test_document_scans_reuse_only_unchanged_current_reads(self) -> None:
        import tempfile

        _current_document.cache_clear()
        self.addCleanup(_current_document.cache_clear)
        text = ("env: {PIN: fixture}\njobs:\n  a:\n    runs-on: linux\n"
                "    steps: &steps [{run: echo original}]\n    mirrors: *steps\n")
        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(sys.modules[__name__], "ROOT", Path(tmp)):
            path = ROOT / ".github/workflows/example.yml"
            path.parent.mkdir(parents=True)
            path.write_text(text, encoding="utf-8")
            with mock.patch.object(yaml, "load", wraps=yaml.load) as parse:
                first = _documents()[path.name]
                first["jobs"]["a"]["steps"][0]["run"] = "edited"
                first["env"]["PIN"] = "changed"
                second = _documents()[path.name]
                self.assertEqual(parse.call_count, 1)
                job = second["jobs"]["a"]
                self.assertIs(job.document, second)
                self.assertIs(job.inherited_env, second["env"])
                self.assertEqual(job.inherited_env["PIN"], "fixture")
                self.assertIs(job["steps"], job["mirrors"])
                self.assertEqual(job["steps"][0]["run"], "echo original")
                path.write_text(text.replace("original", "updated"), encoding="utf-8")
                self.assertEqual(_documents()[path.name]["jobs"]["a"]["steps"][0]["run"], "echo updated")
                self.assertEqual(parse.call_count, 2)
            with mock.patch.object(workflow_jobs, "inheriting", side_effect=lambda doc: doc):
                self.assertIs(type(_documents()[path.name]["jobs"]["a"]), dict)
            with PreFixReader.patched():
                self.assertIs(type(_documents()[path.name]["jobs"]["a"]), dict)
            self.assertIsInstance(_documents()[path.name]["jobs"]["a"], workflow_jobs.Job)

    def _cold_pre_fix_reader(self) -> None:
        # These two tests count misses, including when a worker repeats the suite.
        for reader in (_prefixed_job_map, _prefixed_yaml):
            reader.cache_clear()
            self.addCleanup(reader.cache_clear)

    def test_pre_fix_reader_reuses_exact_text_and_isolates_mutations(self) -> None:
        self._cold_pre_fix_reader()
        text = ("jobs:\n  a:\n    runs-on: cache-fixture\n"
                "    steps:\n      - run: echo cache-fixture\n")
        expected = yaml.safe_load(text)
        changed = text.replace("echo cache-fixture", "echo new-fixture")
        with mock.patch.object(yaml, "safe_load", wraps=yaml.safe_load) as load:
            doc = PreFixReader.document(text)
            jobs = PreFixReader.jobs(text)
            self.assertEqual(doc, expected)
            self.assertEqual(jobs, expected["jobs"])
            doc["jobs"]["a"]["steps"][0]["run"] = "changed by document caller"
            jobs["a"]["steps"][0]["run"] = "changed by job caller"
            self.assertEqual(PreFixReader.document(text), expected)
            self.assertEqual(PreFixReader.jobs(text), expected["jobs"])
            self.assertEqual(load.call_count, 2)
            self.assertEqual(PreFixReader.document(changed)["jobs"]["a"]["steps"][0]["run"],
                             "echo new-fixture")
            self.assertEqual(PreFixReader.jobs(changed)["a"]["steps"][0]["run"], "echo new-fixture")
            self.assertEqual(load.call_count, 4)

    def test_pre_fix_reader_reuses_complete_job_maps_and_preserves_aliases(self) -> None:
        self._cold_pre_fix_reader()
        body = ("    steps: &shared\n      - run: echo full-map-fixture\n"
                "    other: *shared\n")
        text = "name: full-map-fixture\njobs:\n  first:\n" + body + "  second:\n" + body
        text += "  broken:\n    invalid: [\n"
        changed = text.replace("echo full-map-fixture", "echo changed-full-map")
        with mock.patch.object(sys.modules[__name__], "_prefixed_yaml", wraps=_prefixed_yaml) as parse:
            first = PreFixReader.jobs(text)
            self.assertEqual(parse.call_count, 3)
            self.assertEqual(first["broken"], {})
            self.assertIs(first["first"]["steps"], first["first"]["other"])
            self.assertIsNot(first["first"]["steps"], first["second"]["steps"])
            first["first"]["steps"][0]["run"] = "caller mutation"
            again = PreFixReader.jobs(text)
            self.assertEqual(parse.call_count, 3)
            self.assertEqual(again["first"]["steps"][0]["run"], "echo full-map-fixture")
            self.assertIs(again["first"]["steps"], again["first"]["other"])
            self.assertIsNot(again["first"]["steps"], first["first"]["steps"])
            self.assertEqual(PreFixReader.jobs(changed)["second"]["steps"][0]["run"],
                             "echo changed-full-map")
            self.assertEqual(parse.call_count, 6)
            self.assertEqual(PreFixReader.jobs(text), again)

    def test_the_pre_fix_reader_is_the_one_described(self) -> None:
        self.assertEqual(PreFixReader.secret_names({"a": "${{ secrets.X }}", "b": "${{ secrets['Y'] }}"}), {"X"})
        self.assertEqual(PreFixReader.secret_names({"uses": "./x.yml", "secrets": "inherit"}), set())
        text = "on: push\njobs:\n  a:\n    runs-on: x\n  b: # note\n    runs-on: y\n  c:\n    runs-on: z\n"
        self.assertEqual(set(PreFixReader.jobs(text)), {"a", "c"})
        self.assertEqual(set(workflow_jobs.jobs(text)), {"a", "b", "c"})
        self.assertEqual(PreFixReader.environment_values({"environment": "${{ matrix.env }}"}), (set(), set()))
        matrix = {"runs-on": "${{ matrix.runner }}", "strategy": {"matrix": {"runner": ["macos-26", "ubuntu-24.04"]}}}
        self.assertEqual(PreFixReader.runs_on_cells(matrix), ["${{ matrix.runner }}"])
        self.assertEqual(workflow_jobs.runs_on_cells(matrix), ["macos-26", "ubuntu-24.04"])
        self.assertIsNone(workflow_jobs.runs_on_cells({**matrix, "strategy": {"matrix": "${{ fromJSON(x) }}"}}))
        inherited = workflow_jobs.inheriting({"env": {"K": "${{ secrets.S }}"}, "jobs": {"a": {"steps": []}}})
        self.assertEqual(workflow_jobs.secret_names(inherited["jobs"]["a"]), {"S"})
        self.assertEqual(PreFixReader.secret_names(inherited["jobs"]["a"]), set())


    def test_clone_graph_preserves_job_pointers_and_caches_hold_full_workflow_set(self) -> None:
        self.assertGreaterEqual(_prefixed_job_map.cache_info().maxsize, 2048)
        self.assertGreaterEqual(_prefixed_yaml.cache_info().maxsize, 8192)
        self.assertGreaterEqual(_current_document.cache_info().maxsize, 2048)
        text = (
            "env: {TOKEN: secret}\n"
            "jobs:\n"
            "  a:\n"
            "    runs-on: ubuntu-24.04\n"
            "    steps: &s\n"
            "      - run: echo ok\n"
            "    mirrors: *s\n"
        )
        doc = workflow_jobs.document(text)
        cloned = _clone_yaml_graph(doc)
        self.assertEqual(cloned, doc)
        self.assertIsInstance(cloned["jobs"]["a"], workflow_jobs.Job)
        self.assertIs(cloned["jobs"]["a"].document, cloned)
        self.assertIs(cloned["jobs"]["a"].inherited_env, cloned["env"])
        self.assertIs(cloned["jobs"]["a"]["steps"], cloned["jobs"]["a"]["mirrors"])
        cloned["jobs"]["a"]["steps"][0]["run"] = "mutated"
        self.assertEqual(doc["jobs"]["a"]["steps"][0]["run"], "echo ok")


if __name__ == "__main__":
    unittest.main(verbosity=2)
