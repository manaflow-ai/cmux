#!/usr/bin/env python3
"""Full-tree blob:none checkouts leave out the media the job never reads (.github/checkout-lean.json).

A full-tree `filter: blob:none` checkout downloads every blob at the tip: about 570 MiB in cmux, about
470 MiB of it media and QA evidence under cmux-next-ios/verify/. Behind a slow git cache that took a
checkout from about 50 s to 3-5 min (2026-11-03). .github/checkout-lean.json is the one declared table:
its `sparse_checkout` patterns, the jobs proven not to read those paths (`lean`) and the jobs that keep
the full tree with their reason (`full`). actions/checkout runs before any repository file exists, so a
composite action cannot hold the patterns; this test keeps every listed step equal to the table instead.
It fails when

  (a) a `lean` job's blob:none checkout does not use exactly the table's patterns in non-cone mode;
  (b) a full-tree blob:none checkout (no sparse-checkout) is in neither list;
  (c) an entry names a workflow or job that no longer has such a checkout, or has no reason.

A `lean` job may list narrower patterns of its own under `own_patterns`; (a) then holds it to those.

`python3 tests/test_ci_checkout_lean.py --write` adds the table's patterns to every `lean` step that lacks them.
"""

from __future__ import annotations

import json
import re
import sys
import unittest
from pathlib import Path

import yaml

_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _safe_load_yaml(stream):
    return yaml.load(stream, Loader=_YAML_SAFE_LOADER)

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
TABLE = ROOT / ".github" / "checkout-lean.json"
SCHEMA = "checkout-lean/v1"


def table() -> dict:
    data = json.loads(TABLE.read_text(encoding="utf-8"))
    assert data.get("schema") == SCHEMA, f"{TABLE.name}: schema is not {SCHEMA}"
    return data


def blob_none_checkouts():
    """(workflow, job, step index, with) for every actions/checkout step with filter blob:none."""
    for path in sorted(WORKFLOWS.glob("*.y*ml")):
        doc = _safe_load_yaml(path.read_text(encoding="utf-8")) or {}
        for job_id, job in (doc.get("jobs") or {}).items():
            for i, step in enumerate((job or {}).get("steps") or []):
                uses = str((step or {}).get("uses") or "")
                options = (step or {}).get("with") or {}
                if uses.startswith("actions/checkout@") and str(options.get("filter", "")) == "blob:none":
                    yield path.name, str(job_id), i, options


def patterns(options: dict) -> list[str] | None:
    raw = options.get("sparse-checkout")
    return None if raw is None else [line.strip() for line in str(raw).splitlines() if line.strip()]


def is_lean(options: dict, want: list[str]) -> bool:
    return patterns(options) == want and options.get("sparse-checkout-cone-mode") is False


def wanted(data: dict, wf: str, job: str) -> list[str]:
    """The patterns a lean job must use: its own `own_patterns` entry, else the table's."""
    return data.get("own_patterns", {}).get(wf, {}).get(job, data["sparse_checkout"])


def is_allow_list(options: dict) -> bool:
    """A sparse checkout that takes only the paths it names, not the whole tree minus some."""
    found = patterns(options)
    return bool(found) and found[0] != "/*"


class CheckoutLeanTest(unittest.TestCase):
    def setUp(self):
        self.table = table()
        self.want = self.table["sparse_checkout"]
        self.steps = list(blob_none_checkouts())

    def test_lean_jobs_use_the_declared_patterns(self):
        bad = []
        for wf, job, i, options in self.steps:
            if is_allow_list(options):
                continue  # names the paths it takes (the signer's controls checkout), so it is already narrower
            if job in self.table["lean"].get(wf, {}) and not is_lean(options, wanted(self.table, wf, job)):
                bad.append(f"{wf} :: {job} step {i}: sparse-checkout {patterns(options)!r}, "
                           f"cone mode {options.get('sparse-checkout-cone-mode')!r}")
        self.assertEqual(bad, [], f"run `python3 tests/test_ci_checkout_lean.py --write`, or move the job to "
                                  f"`full` in {TABLE.name} with its reason:\n" + "\n".join(bad))

    def test_every_full_tree_blob_none_checkout_is_declared(self):
        undeclared = sorted({f"{wf} :: {job}" for wf, job, _, options in self.steps
                             if patterns(options) is None and job not in self.table["lean"].get(wf, {})
                             and job not in self.table["full"].get(wf, {})})
        self.assertEqual(undeclared, [], f"a full-tree blob:none checkout downloads every blob, "
                                         f"{self.want[1:]} included: prove the job reads none of them and add it to "
                                         f"`lean` in {TABLE.name}, or add it to `full` with the reason it needs them:\n"
                                         + "\n".join(undeclared))

    def test_entries_are_live_and_reasoned(self):
        live = {(wf, job) for wf, job, _, options in self.steps
                if patterns(options) is None or is_lean(options, wanted(self.table, wf, job))}
        stale, unreasoned = [], []
        for kind in ("lean", "full"):
            for wf, jobs in self.table[kind].items():
                for job, reason in jobs.items():
                    if (wf, job) not in live:
                        stale.append(f"{kind}: {wf} :: {job}")
                    if len(str(reason).strip()) < 20:
                        unreasoned.append(f"{kind}: {wf} :: {job}")
        self.assertEqual(stale, [], "no full-tree or lean blob:none checkout there any more: drop the entry")
        self.assertEqual(unreasoned, [], "each entry says what the job reads, or why it needs the full tree")

    def test_patterns_keep_the_tree_and_drop_only_named_paths(self):
        self.assertEqual(self.want[0], "/*")
        self.assertTrue(all(p.startswith("!/") and p.endswith("/") for p in self.want[1:]), self.want)

    def test_own_patterns_name_live_lean_jobs_and_only_narrow_the_table(self):
        for wf, jobs in self.table.get("own_patterns", {}).items():
            for job, own in jobs.items():
                self.assertIn(job, self.table["lean"].get(wf, {}), f"{wf} :: {job} has own_patterns but is not lean")
                self.assertEqual(own[0], "/*", f"{wf} :: {job}: own patterns start from the whole tree")
                for pattern in self.want[1:]:
                    covered = any(drop.startswith("!/") and pattern[1:].startswith(drop[1:]) for drop in own[1:])
                    self.assertTrue(covered, f"{wf} :: {job}: own patterns must keep the table's drop {pattern}")

    def test_ci_web_validation_jobs_keep_sparse_blob_none_checkouts(self):
        """ci-web.yml validation jobs avoid full-tree checkouts while keeping every
        shared Bun cache lockfile and required external input in their sparse patterns."""
        doc = _safe_load_yaml((WORKFLOWS / "ci-web.yml").read_text(encoding="utf-8")) or {}
        shared_locks = (
            "/web/bun.lock",
            "/webviews/bun.lock",
            "/cmux-tui/frontends/web/bun.lock",
            "/scripts/react-doctor/bun.lock",
            "/agent-chat/bun.lock",
            "/backend/bun.lock",
        )
        allow_list_jobs = {
            "web-typecheck": (
                "/.gitmodules",
                "/.github/actions/",
                "/scripts/ci/",
                "/web/",
                "/config/iroh/managed-relay-catalog.json",
                "/workers/presence/src/generated/managedRelayCatalog.ts",
                *shared_locks[1:],
            ),
            "webviews-typecheck": (
                "/.gitmodules",
                "/.github/actions/",
                "/.node-version",
                "/scripts/ci/",
                "/scripts/web_lint_prepush.py",
                "/webviews/",
                "/schemas/",
                "/Packages/macOS/CmuxNext/Sources/**/*.xcstrings",
                "/release-notes/next/highlights/",
                "/cmux-tui/rust-toolchain.toml",
                "/cmux-tui/crates/acpmux/spec/acpmux-protocol.json",
                "/cmux-tui/crates/cmux-github-refs/",
                shared_locks[0],
                *shared_locks[2:],
            ),
            "web-production-build": (
                "/.gitmodules",
                "/.github/actions/",
                "/scripts/ci/",
                "/web/",
                "/CHANGELOG.md",
                "/config/iroh/managed-relay-catalog.json",
                "/workers/presence/src/generated/managedRelayCatalog.ts",
                *shared_locks[1:],
            ),
            "web-instant-navigation": (
                "/.gitmodules",
                "/.github/actions/",
                "/scripts/ci/",
                "/web/",
                "/CHANGELOG.md",
                "/config/iroh/managed-relay-catalog.json",
                "/workers/presence/src/generated/managedRelayCatalog.ts",
                *shared_locks[1:],
            ),
            "web-db-migrations": (
                "/.gitmodules",
                "/.github/actions/",
                "/scripts/ci/",
                "/web/",
                *shared_locks[1:],
            ),
        }
        for job_id, must_include in allow_list_jobs.items():
            with self.subTest(job=job_id):
                checkout = next(
                    step
                    for step in doc["jobs"][job_id]["steps"]
                    if str(step.get("uses", "")).startswith("actions/checkout@")
                )
                opts = checkout.get("with") or {}
                self.assertEqual(opts.get("filter"), "blob:none")
                self.assertIs(opts.get("sparse-checkout-cone-mode"), False)
                entries = patterns(opts) or []
                self.assertTrue(is_allow_list(opts), f"{job_id} should use an allow-list sparse checkout")
                for pattern in must_include:
                    self.assertIn(pattern, entries)

        # web-tests (4 shards) keeps its lean blob:none checkout declared in checkout-lean.json.
        wt_checkout = next(
            step
            for step in doc["jobs"]["web-tests"]["steps"]
            if str(step.get("uses", "")).startswith("actions/checkout@")
        )
        wt_opts = wt_checkout.get("with") or {}
        self.assertEqual(wt_opts.get("filter"), "blob:none")
        self.assertTrue(is_lean(wt_opts, wanted(self.table, "ci-web.yml", "web-tests")))
        wt_entries = patterns(wt_opts) or []
        self.assertIn("!/cmux-next-ios/", wt_entries)
        self.assertIn("!/webviews/", wt_entries)
        self.assertIn("/webviews/bun.lock", wt_entries)

    def test_sparse_checkout_jobs_calling_fast_gate_webviews_checks_include_web_lint_prepush(self):
        """Any sparse-checkout job running fast_gate_webviews_checks.py must check out
        /scripts/web_lint_prepush.py, which fast_gate_webviews_checks.py imports."""
        checked = 0
        for wf_path in sorted(WORKFLOWS.glob("*.y*ml")):
            raw = wf_path.read_text(encoding="utf-8")
            if "fast_gate_webviews_checks.py" not in raw:
                continue
            doc = _safe_load_yaml(raw) or {}
            for job_id, job in (doc.get("jobs") or {}).items():
                steps = (job or {}).get("steps") or []
                if not any("fast_gate_webviews_checks.py" in str((s or {}).get("run") or "") for s in steps):
                    continue
                for step in steps:
                    if not isinstance(step, dict):
                        continue
                    if not str(step.get("uses", "")).startswith("actions/checkout@"):
                        continue
                    opts = step.get("with") or {}
                    if opts.get("repository") or opts.get("path"):
                        continue
                    entries = patterns(opts)
                    if entries is None:
                        continue
                    checked += 1
                    with self.subTest(workflow=wf_path.name, job=job_id):
                        if is_allow_list(opts):
                            covered = any(
                                p in ("/scripts/web_lint_prepush.py", "scripts/web_lint_prepush.py", "/scripts/", "scripts/")
                                for p in entries
                            )
                            self.assertTrue(
                                covered,
                                f"{wf_path.name} :: {job_id} invokes fast_gate_webviews_checks.py "
                                f"with allow-list sparse-checkout missing /scripts/web_lint_prepush.py: {entries!r}",
                            )
                        else:
                            excluded = any(
                                p in ("!/scripts/", "!/scripts/web_lint_prepush.py")
                                for p in entries
                            )
                            reincluded = any(
                                p in ("/scripts/web_lint_prepush.py", "/scripts/")
                                for p in entries
                            )
                            self.assertFalse(
                                excluded and not reincluded,
                                f"{wf_path.name} :: {job_id} excludes scripts/web_lint_prepush.py: {entries!r}",
                            )
        self.assertGreaterEqual(checked, 1, "expected at least ci-web.yml :: webviews-typecheck to be checked")

    def test_backend_relay_and_web_validation_jobs_keep_sparse_allow_lists(self):
        """High-frequency backend, relay, and web-validation jobs avoid full-tree checkouts
        while retaining their declared inputs and local actions."""
        checks = {
            "backend.yml": {
                job: ("/.gitmodules", "/.github/actions/", "/scripts/ci/", "/backend/", "/schemas/link-token/", "/cmux-tui/crates/cmux-cloud-wire/src/generated/", "/Native/OptChat/chief-kernel/src/turn_checks.md", "/scripts/cmux-next/release/")
                for job in (
                    "api-workerd",
                    "test",
                    "vitess-development",
                    "migrations-development",
                    "preview",
                    "migrations-push-guard",
                    "promote-gates",
                    "rollback-production",
                    "deploy-production",
                )
            },
            "backend-migrations.yml": {
                job: ("/.gitmodules", "/backend/", "/clients/ts/", "/workers/cmux-vm/sdk/", "/scripts/cmux-next/release/bun.lock")
                for job in ("apply-staging", "apply-production", "gate")
            },
            "cloudflare-relay.yml": {
                "cloudflare-relay": (
                    "/.gitmodules",
                    "/.gitignore",
                    "/.github/actions/",
                    "/.node-version-22",
                    "/scripts/ci/",
                    "/cmux-tui/",
                ),
            },
            "web-validation.yml": {
                "build": (
                    "/.gitmodules",
                    "/.github/actions/",
                    "/scripts/ci/",
                    "/web/",
                    "/CHANGELOG.md",
                    "/config/iroh/managed-relay-catalog.json",
                    "/workers/presence/src/generated/managedRelayCatalog.ts",
                ),
                "database": ("/.gitmodules", "/.github/actions/", "/scripts/ci/", "/web/", "/schemas/", "/clients/ts/"),
                "web-validation": ("/.gitmodules", "/.github/actions/", "/scripts/ci/"),
            },
        }
        for wf_name, jobs in checks.items():
            doc = _safe_load_yaml((WORKFLOWS / wf_name).read_text(encoding="utf-8")) or {}
            for job_id, must_include in jobs.items():
                with self.subTest(workflow=wf_name, job=job_id):
                    checkout = next(
                        step
                        for step in doc["jobs"][job_id]["steps"]
                        if str(step.get("uses", "")).startswith("actions/checkout@")
                    )
                    opts = checkout.get("with") or {}
                    self.assertEqual(opts.get("filter"), "blob:none")
                    self.assertIs(opts.get("sparse-checkout-cone-mode"), False)
                    self.assertTrue(is_allow_list(opts), f"{wf_name} :: {job_id} should use an allow-list sparse checkout")
                    entries = patterns(opts) or []
                    for pattern in must_include:
                        self.assertIn(pattern, entries)


    def test_cloud_worker_and_maintenance_jobs_keep_sparse_allow_lists(self):
        """Cloud worker and storage maintenance jobs avoid full-tree checkouts while
        keeping their required cross-directory inputs and local actions."""
        cmux_vm_req = (
            "/.gitmodules",
            "/.github/actions/",
            "/.github/workflows/cmux-vm.yml",
            "/.node-version",
            "/scripts/ci/",
            "/workers/cmux-vm/",
            "/libs/svix-webhook/",
            "/libs/vm-instance-identity/",
            "/images/cmux-vm/",
            "/web/scripts/cmux-vm-image/",
            "/scripts/cmux-next/",
            "/Packages/macOS/CmuxNext/Sources/CmuxNextCloudCredentials/",
            "/tests/fixtures/model-stub/",
        )
        checks = {
            "cmux-vm.yml": {
                job: cmux_vm_req
                for job in (
                    "check",
                    "hyperdrive-ensure",
                    "deploy-preview",
                    "deploy-staging",
                    "smoke-staging",
                    "deploy-production",
                    "smoke-production",
                    "image-roll-settle",
                    "tail-production",
                    "sweep-orphans-production",
                    "tail-staging",
                    "journey-machines-staging",
                    "db-connections-staging",
                    "db-connections-production",
                    "db-fault-staging",
                    "migrate-staging",
                )
            },
            "storage-maintenance.yml": {
                job: ("/.gitmodules", "/.github/actions/", "/scripts/ci/")
                for job in ("actions-artifacts", "r2-cache", "r2-census-binaries", "r2-census-cef", "r2-census-ci-cache")
            },
            "device-hub.yml": {
                job: ("/.gitmodules", "/.node-version-22", "/workers/device-hub/")
                for job in ("test", "deploy-dev", "deploy-prod")
            },
            "cloud-vm-migrate.yml": {
                job: ("/.gitmodules", "/.github/actions/", "/scripts/ci/", "/web/")
                for job in ("preflight", "migrate-staging", "migrate-production")
            },
            "mobile-worker-dev-deploy.yml": {
                "dev-db": ("/.gitmodules", "/.github/actions/", "/scripts/ci/", "/backend/", "/clients/ts/", "/workers/cmux-vm/sdk/"),
                "dev-db-after": ("/.gitmodules", "/.github/actions/", "/scripts/ci/", "/backend/", "/clients/ts/", "/workers/cmux-vm/sdk/"),
                "deploy-dev": (
                    "/.gitmodules",
                    "/.github/actions/",
                    "/.node-version-22",
                    "/scripts/ci/",
                    "/cmux-next-ios/backend/",
                    "/cmux-next-ios/contract/",
                    "/cmux-tui/crates/cmux-transport/tests/vectors/",
                    "/Packages/Shared/CmuxTelemetryUplink/Sources/CmuxTelemetryUplink/",
                ),
            },
        }
        for wf_name, jobs in checks.items():
            doc = _safe_load_yaml((WORKFLOWS / wf_name).read_text(encoding="utf-8")) or {}
            for job_id, must_include in jobs.items():
                with self.subTest(workflow=wf_name, job=job_id):
                    checkout = next(
                        step
                        for step in doc["jobs"][job_id]["steps"]
                        if isinstance(step, dict)
                        and str(step.get("uses", "")).startswith("actions/checkout@")
                        and not (step.get("with") or {}).get("repository")
                    )
                    opts = checkout.get("with") or {}
                    self.assertEqual(opts.get("filter"), "blob:none")
                    self.assertIs(opts.get("sparse-checkout-cone-mode"), False)
                    self.assertTrue(is_allow_list(opts), f"{wf_name} :: {job_id} should use an allow-list sparse checkout")
                    entries = patterns(opts) or []
                    for pattern in must_include:
                        self.assertIn(pattern, entries)


def write() -> int:
    """Insert the table's patterns after `filter: blob:none` in each lean step that lacks them."""
    data = table()
    want = data["sparse_checkout"]
    todo = {}
    for wf, job, i, options in blob_none_checkouts():
        if job in data["lean"].get(wf, {}) and patterns(options) is None:
            todo.setdefault(wf, set()).add(job)
    for wf, jobs in todo.items():
        path = WORKFLOWS / wf
        lines = path.read_text(encoding="utf-8").splitlines(keepends=True)
        out, job = [], None
        for line in lines:
            m = re.match(r"^  ([A-Za-z0-9_-]+):\s*$", line)
            if m:
                job = m.group(1)
            out.append(line)
            f = re.match(r"^(\s+)filter: blob:none\b", line)
            if f and job in jobs:
                pad = f.group(1)
                out.append(f"{pad}sparse-checkout-cone-mode: false # patterns: .github/checkout-lean.json\n")
                out.append(f"{pad}sparse-checkout: |\n")
                out.extend(f"{pad}  {p}\n" for p in want)
        path.write_text("".join(out), encoding="utf-8")
        print(f"{wf}: {', '.join(sorted(jobs))}")
    return 0


if __name__ == "__main__":
    if sys.argv[1:] == ["--write"]:
        sys.exit(write())
    unittest.main()
