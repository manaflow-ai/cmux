# Classic Cloud → cmux-next Cloud migration

Status: implementation and offline verification are complete. Production and staging writes were intentionally not performed in this branch.

## Systems and source of truth

Classic Cloud is the `web/` service and `cmux-prod` database. Stack Auth owns login identities and personal teams. Classic billing is represented by Stack read-only plan metadata, with Stripe customer and subscription IDs in the billing records. Classic VM lifecycle is in `cloud_vms`, `cloud_vm_leases`, `cloud_vm_usage_events`, and `cloud_vm_billing_grants`. Freestyle owns the actual VM, its persistent home volume, and the provider-side VM identity.

cmux-next Cloud is the `backend/` Worker. Stack Auth remains the login authority. The API's PlanetScale projections include `users`, `teams`, `memberships`, and `hosts`. Cloud VM state is owned by one `CloudDO` per personal team, with durable `machine`, `ledger`, `snapshot`, `tombstone`, and audit rows. The provider is still Freestyle, and its guarded driver only accepts the environment's `cmuxnp-<env>-cld-` name prefix and matching cmux-next tags.

## Mapping

| Classic | cmux-next | Preservation rule |
| --- | --- | --- |
| Stack `user.id` | `users.stack_user_id` and `users.id` | Keep the exact Stack ID. Never copy passwords or tokens. |
| Stack personal team ID | `teams.stack_team_id`, `teams.id`, `memberships` owner | Keep the exact team ID and owner relationship. |
| email/display name | `users.email`, `users.display_name` | Read-only copy. Stack remains authoritative for future edits. |
| active paid plan and Stripe IDs | entitlement adapter / next billing projection | Copy the plan and billing references once. Do not create a Checkout Session, invoice, or subscription. |
| `cloud_vms` row | CloudDO machine reference and ledger seed | Preserve Classic ID, status, image, size, display name, provider VM ID, and provider name. The reference is marked `classic: true`. |
| Freestyle VM and home volume | existing provider resource | No stop, start, resize, delete, snapshot, or rename. Identity must be verified by a read-only provider lookup before an operator applies. |
| workspace settings and file manifest | workspace manifest adapter | Copy settings and SHA-256/byte-count manifests first. Content transfer is a separate, verified operation and is never inferred from a manifest. |
| leases and usage events | audit/import receipt | Historical billing/lifecycle events remain provenance. New usage is emitted by cmux-next after cutover. |

The migration core is in `backend/apps/api/src/migration/classic-cloud.ts`. It has no provider, Stripe, Stack, or database client. An operator supplies adapters for the target system. The checked-in CLI uses a file adapter for rehearsal and is safe by default.

## Safety gates

* The CLI defaults to dry-run. Writes require both `--apply` and `--allow-write`.
* Migration is per account and resumable through a versioned receipt key. A retry after a completed receipt is a no-op.
* Every source account, machine, provider ID, plan, and file manifest is validated before the first write.
* A non-destroyed VM whose provider name does not have the next environment prefix is refused. `--allow-legacy-provider-references` is for a reviewed staging fixture only. It does not make provider calls and must never be used for production.
* The migration target adapter has a rollback hook. Rollback deletes only rows carrying this migration receipt and never calls Freestyle.
* A production snapshot run must use read-only credentials and `--shape-report`. It prints counts and plan-shape totals only, never account rows, emails, tokens, or provider IDs.

## Rollback

Before each account is applied, capture a source snapshot hash and the target receipt key. If any target write fails, the adapter rollback hook runs. After a successful account, rollback is limited to the target rows and manifests written by that receipt. Freestyle is left untouched. If provider identity verification fails, stop the account and leave both systems unchanged. A cutover rollback is a routing decision in the deployment layer. It does not delete or pause a VM.

## Semi-live test procedure

1. Use a non-production Stack project and Stripe test mode. Create five accounts named `migration-test-<model>-<n>`, verify email/login, and upgrade each using a test subscription or approved internal test path. Never use a live payment method.
2. Create one Freestyle VM per account with the `migration-test-<model>` tag. Put a marker file in its home volume and record its SHA-256. Do not touch any VM without that tag.
3. Export a read-only Classic snapshot containing account, entitlement, VM identity, settings, workspace manifest, and file hashes. Run the CLI without `--apply` and review the plan.
4. Verify each provider name and tag with a read-only Freestyle lookup. The name must already be `cmuxnp-stg-cld-*` for the staging target. The migration never renames or adopts a legacy name.
5. Apply to a cmux-next staging target with the explicit write flags. Verify Stack login, the Pro entitlement, machine listing, provider ID/name, marker-file hash, settings, and workspace manifest. Run the migration a second time and verify no row count or provider call changes.
6. Exercise signup and Stripe-test upgrade on both services after the migration. Confirm the original test subscription ID remains the only active subscription and no new Checkout Session or invoice exists.
7. Delete only the tagged test VMs after evidence is recorded. Confirm zero production resources were changed.

## What this branch verified

`backend/apps/api/scripts/classic-cloud-migration-e2e.ts` runs the five-account flow with real file hashes and Stripe-test-shaped entitlement records, checks login identity preservation, Pro entitlement, VM references, workspace manifests, idempotent retries, and zero provider/production writes.

A read-only probe against the rotated staging migration credential succeeded (`GET /internal/v1/migrations/classic/machines` returned an empty, provenance-scoped list). The live account/VM rehearsal was intentionally refused. The staging Classic deployment's approved secret inventory points at the production Stack project, while the available non-production Stack project receives `401 unauthorized` from that deployment. Creating accounts or Freestyle VMs through that identity plane would violate the no-production-writes rule. No Stack account, Stripe object, PlanetScale row, Freestyle VM, or customer resource was created. A live semi-production run remains a release prerequisite after staging is given a non-production Stack identity plane and an approved test-account path.

## Open risks

* Existing Classic Freestyle names and tags may not satisfy cmux-next's guarded prefix. Such machines must be migrated through a separately reviewed provider-side identity transition or a planned data-copy workflow. This branch deliberately refuses to guess.
* Workspace file content is represented by a verified manifest. A content copier and post-copy hash check must be connected before claiming full file-content migration.
* Billing entitlement writes need a production-specific adapter that uses the existing Stack/next billing authority and does not create Stripe objects.
* The final cutover still needs protected staging and production migration rehearsals, authenticated API smoke checks, and a routing rollback decision.
