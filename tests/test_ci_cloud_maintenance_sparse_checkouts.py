#!/usr/bin/env python3
"""Guard allow-list sparse blob:none checkouts across cloud worker and maintenance workflows."""
from __future__ import annotations

import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]


def _sparse_entries(raw: object) -> list[str]:
    if not isinstance(raw, str):
        return []
    return [line.strip() for line in raw.splitlines() if line.strip() and not line.strip().startswith("#")]


class CloudAndMaintenanceSparseCheckoutsTest(unittest.TestCase):
    def _assert_jobs_sparse(self, workflow_name: str, jobs_required: dict[str, tuple[str, ...]]) -> None:
        doc = yaml.safe_load((ROOT / ".github/workflows" / workflow_name).read_text(encoding="utf-8")) or {}
        jobs = doc.get("jobs") or {}
        for job_id, must_include in jobs_required.items():
            with self.subTest(workflow=workflow_name, job=job_id):
                steps = jobs[job_id]["steps"]
                checkout = next(
                    s for s in steps
                    if isinstance(s, dict)
                    and str(s.get("uses", "")).startswith("actions/checkout@")
                    and not (s.get("with") or {}).get("repository")
                )
                opts = checkout.get("with") or {}
                self.assertEqual(opts.get("filter"), "blob:none")
                self.assertIs(opts.get("sparse-checkout-cone-mode"), False)
                entries = _sparse_entries(opts.get("sparse-checkout"))
                self.assertTrue(entries and entries[0] != "/*", f"{workflow_name}:{job_id} must use allow-list sparse checkout")
                for pattern in must_include:
                    self.assertIn(pattern, entries)

    def test_cmux_vm_jobs_keep_sparse_allow_lists(self) -> None:
        req = (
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
            "/scripts/cmux-next/release/",
            "/Packages/macOS/CmuxNext/Sources/CmuxNextCloudCredentials/",
            "/tests/fixtures/model-stub/",
        )
        jobs = (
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
        self._assert_jobs_sparse("cmux-vm.yml", {j: req for j in jobs})

    def test_storage_maintenance_jobs_keep_sparse_allow_lists(self) -> None:
        req = ("/.gitmodules", "/.github/actions/", "/scripts/ci/")
        jobs = ("actions-artifacts", "r2-cache", "r2-census-binaries", "r2-census-cef", "r2-census-ci-cache")
        self._assert_jobs_sparse("storage-maintenance.yml", {j: req for j in jobs})

    def test_device_hub_jobs_keep_sparse_allow_lists(self) -> None:
        req = ("/.gitmodules", "/.node-version-22", "/workers/device-hub/")
        self._assert_jobs_sparse("device-hub.yml", {j: req for j in ("test", "deploy-dev", "deploy-prod")})

    def test_cloud_vm_migrate_jobs_keep_sparse_allow_lists(self) -> None:
        req = ("/.gitmodules", "/.github/actions/", "/scripts/ci/", "/web/")
        self._assert_jobs_sparse("cloud-vm-migrate.yml", {j: req for j in ("preflight", "migrate-staging", "migrate-production")})

    def test_mobile_worker_dev_deploy_jobs_keep_sparse_allow_lists(self) -> None:
        db_req = ("/.gitmodules", "/.github/actions/", "/scripts/ci/", "/backend/")
        deploy_req = (
            "/.gitmodules",
            "/.github/actions/",
            "/.node-version-22",
            "/scripts/ci/",
            "/cmux-next-ios/backend/",
            "/cmux-next-ios/contract/",
            "/cmux-tui/crates/cmux-transport/tests/vectors/",
            "/Packages/Shared/CmuxTelemetryUplink/Sources/CmuxTelemetryUplink/",
        )
        self._assert_jobs_sparse(
            "mobile-worker-dev-deploy.yml",
            {"dev-db": db_req, "deploy-dev": deploy_req, "dev-db-after": db_req},
        )


if __name__ == "__main__":
    unittest.main()
