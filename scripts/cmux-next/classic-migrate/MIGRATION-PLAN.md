# Classic Cloud → cmux NEXT Cloud: migration plan

Scope: move a classic Cloud customer (account, paid plan, Cloud machines with their files, settings) onto NEXT
Cloud without disrupting classic or any production machine. This plan builds on the existing `classic-migrate` CLI
(README.md) and adds three things: a NEXT admission preflight, an all-accounts census, and a batch runner with a
test-account guard, plus an end-to-end harness (`e2e.ts`) that proves the customer journey on staging.

## 1. Where each side lives

| | Classic Cloud | NEXT Cloud |
| --- | --- | --- |
| Identity | Stack project (sign-in service); classic mirrors users, teams and memberships into `hexclave_*` tables | Same Stack project. NEXT derives `user_<sha256(stack:<project>:<user>)[:20]>`, personal team `team_<sha256(personal:<user_>)[:20]>`, shared team `team_<sha256(stack-team:<project>:<team>)[:20]>` (ids.ts) |
| Plan | `cmuxPlan` (written by the billing webhook from the paid subscription), `cmuxVmPlan` (operator grant) on the Stack record; company email domains | Reads the same Stack fields (cloud-plan.ts `cloudPlanId`, platform `Entitlements.ts`), plus `cmuxNextPlan` for NEXT purchases |
| Billing | Payment-provider customer and subscriptions mirrored in `stripe_customers` / `stripe_subscriptions`; App Store rows in `apple_subscriptions` | No migration of billing: a classic subscription keeps paying for both apps (same products, same Stack field). NEXT sells its own `next_*` plans separately |
| Machines | `cloud_vms` rows over provider VMs (Freestyle), sized by `provider_metadata.cmuxResourceReservation` | CloudDO machine rows in cmux-platform over VM API snapshots; the platform's internal route imports a classic VM's provider VM as a snapshot and boots a machine from it |
| Files and workspaces | On the VM's disk | On the copy's disk (a snapshot of the classic disk at import time) |
| Desktop state | Classic app session file and settings | NEXT imports them on the Mac (classic-migration-DESIGN.md, `migrate.classic`): not part of this server-side migration |

## 2. Mapping (what happens to each customer-visible thing)

| Classic object | Action | NEXT result | Survives? |
| --- | --- | --- | --- |
| Stack user, password, OAuth links | carried | Same sign-in; NEXT materializes the user at first call (`user.ensure`) | yes, nothing written |
| Teams, memberships | carried | NEXT mirrors Stack teams | yes |
| Paid plan (Pro, Max, Plus, Team, Founders) | carried | NEXT reads `cmuxPlan` / `cmuxVmPlan` as is | yes, proven by e2e `next-login` |
| Company grant | carried | Same domain rule | yes |
| Applied admin grant | carried (it is already in `cmuxPlan`/`cmuxVmPlan`) | | yes |
| Open (unapplied) admin grant | not-migrated | Classic applies it at next sign-in, then NEXT reads it | after the person signs in once |
| Running or paused Freestyle VM | copy | A NEXT machine from a snapshot of its disk, same size where NEXT's plan offers it, owned by the creator in the personal or shared team | yes, if admitted (section 4) |
| Destroyed, failed, provisioning VM | not-migrated | | nothing to copy |
| Files, git repos, dotfiles on the VM disk | copy (part of the disk) | Byte-identical at snapshot time, proven by e2e manifest | yes |
| Writes on classic after the snapshot | not carried | | **no**: see cutover, section 5 |
| Classic VM snapshots | not-migrated | | stay on classic |
| Publications (public URLs), custom domains | not-migrated | Publish again on NEXT | **no**, manual step |
| Mac tunnels | not-migrated | NEXT enrolls its own devices | re-enroll on first NEXT launch |
| `crk_` API keys, `crt_` route tokens | not-migrated | Stay valid on classic; NEXT keys are new | **no**, customer makes new keys |
| App Store subscription | not-migrated | Stays on App Store billing | yes, it keeps paying |
| Payment-provider customer and subscription | link (report only) | Not moved, not duplicated | yes, it keeps paying; no new charge |
| Runs, vault transcripts | not-migrated | | stay on classic |

## 3. Safety rules the code enforces

- Classic is never written. Every classic read is one `BEGIN READ ONLY` transaction with `SET TRANSACTION READ ONLY`,
  a 15 s statement timeout, a `transaction_read_only = on` check, a SELECT-only guard and `ROLLBACK` (source.ts). The
  census runs each optional count in its own such transaction.
- A classic VM is copied, never moved: the import snapshots the provider VM without stopping, pausing, resizing or
  deleting it (cmux-vm `classic-imports.ts`). The classic row, VM, billing and keys stay.
- Every NEXT write carries migration provenance; rollback deletes only rows with that provenance (platform
  `ClassicMigration.ts`).
- `batch` is a dry run unless `--execute`. With `--execute` it refuses any subject that has a user outside
  `--test-tag migration-test-LABEL` (only the e2e harness's `cmux-staging-smoke+<tag>-…@manaflow.dev` accounts); real customers need `--allow-real-customers --approval REF`. It never sends a copy NEXT would
  refuse.
- The production census (`--allow-production-read`) prints counts and salted hashes only, never ids, emails or
  names, and `--reveal-ids` is refused with it.
- The e2e harness refuses the production sign-in project and any live-mode payment key, and tags every resource
  (`migration-test-<label>`).

## 4. NEXT admission: the gaps the census found

The platform waives machine counts for migrated machines but keeps two checks: the plan must allow Cloud machines,
and must offer the size. `admission.ts` pins the platform's `Plan.ts` limits and the census applies them to every
live classic VM. A read-only production census (counts only; numbers in the operator's private report) found four
refusal classes. Each is a decision before customer migration:

1. **Free-access machines** (`cloud.plan.required`, personal): classic lets an unpaid account keep machines during
   its free access window; NEXT gives an unpaid account none. Recommendation: migrate them only after the person
   pays, or give NEXT a time-boxed migration grant.
2. **Shared machines paid by a member's personal plan** (`cloud.plan.required`, shared): classic falls back to a
   member's personal Pro/Max when the team has no plan of its own; NEXT admits a shared machine under the team's
   record only. Recommendation: the platform's migration admission uses the creator's plan for a shared copy, or
   the operator sets `cmuxVmPlan` on those teams first.
3. **Sizes NEXT does not offer** (`cloud.size.locked`): classic's `lgx` (24 GiB) and `xl` (32 GiB) on Pro/Team, and
   team entitlement overrides. Recommendation: the migration admission accepts the classic shape as is (the
   platform's `withChiefAddon` already widens limits the same way); otherwise those customers lose their machine
   size.
4. **Owner needs a decision** (team missing from the mirror, no members, sole member not the creator, sole member
   with a team subscription): an operator decides personal or team, then re-plans.

**Decision (2026-12-17, default chosen for this work; the product owner can override):** refuse all four until each
has a written rule. The code already does this: `batch` reports the copies in gaps 1-3 as refused, the plan marks
gap 4 as needs-decision, and nothing is sent for them. Each gap opens only with its own rule, a change to
`admission.ts` (and to the platform's admission for 1-3), and a test.

### Blocker found by the staging run: a classic disk cannot bind on NEXT

With the staging internal token, the copy works: the import snapshots the classic VM, CloudDO records it and creates a
machine from it, and re-runs and rollback behave. The machine then never becomes usable. NEXT marks a machine running
only after its guest's `cmux-host` service binds with the machine's bind token, and the classic image has no
`cmux-host` (a tagged classic staging VM: Ubuntu 24.04, x86_64, six cmux units and the classic cmux tools, no
`cmux-host` binary, `systemctl is-active cmux-host` inactive). The machine ends `cloud.machine.never_bound` after 300 s
and its VM is removed. Every migrated machine would fail this way.

The fix is in the platform, not here: a machine created from a `classic.migration_id` snapshot must get `cmux-host`
(and its bind config) before the bind deadline, for example a first-boot install over the VM API's provider exec,
or a classic boot path that starts from a NEXT image and attaches the classic disk as data. Until then `batch
--execute` must not run for any real customer. The e2e harness reports this exactly (`machine failed:
cloud.machine.never_bound`).

## 5. Cutover per account (production runbook, not run)

1. `census --allow-production-read` (counts), then `batch --all-live` (dry run) for the wave.
2. Tell the customer the copy time (out of scope here: no messages were sent).
3. `batch --execute --allow-real-customers --approval REF --subject ...` for the wave, `--max-failures 3`.
4. `verify` each ledger. The customer signs in to NEXT and checks the machine.
5. The classic VM keeps running until the customer confirms; writes after the snapshot are not carried. For a
   customer who keeps working on classic, roll back and re-copy (`apply --fresh`) when they switch.
6. Classic machines are retired by classic's own flow, never by this tool.

## 6. Rollback

- Per VM or per subject: `rollback --ledger FILE` deletes the NEXT machine, its snapshot row and the VM API import
  (platform route DELETE), idempotent; `verify` must then show none. Classic was never changed, so there is nothing
  to restore there.
- A killed run: re-run the same command; the ledger resumes and re-sends at most the one in-flight request.
- Re-migration after a rollback: `apply --fresh` (new attempt id, no reuse of rolled-back keys).
- Billing: nothing was moved, so there is nothing to undo. The e2e checks that no NEXT subscription and no extra
  paid invoice appear.

## 7. Verification

| Level | What | Command |
| --- | --- | --- |
| Unit | planner, ownership, read-only guard, ledger, admission pins, census buckets, batch guards | `bun test scripts/cmux-next/classic-migrate </dev/null` |
| Integration | apply killed mid-request, resumed, verified, rolled back twice, `--fresh`; 300 random fault sequences; batch over a fake platform | same |
| Dry run on real data | census over every classic account, counts and shapes only | `main.ts census --allow-production-read` |
| End to end | staging: test accounts, TEST-mode Pro upgrade, VMs with real content, NEXT sign-in and entitlement, dry run, migrate, content byte-identical on NEXT, idempotent re-run, new sign-ups and upgrades on both sides, billing not doubled, rollback, teardown | `e2e.ts --tag migration-test-<label>` |
