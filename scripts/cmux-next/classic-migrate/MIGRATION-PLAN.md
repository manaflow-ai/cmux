# Classic Cloud → cmux-next Cloud: migration plan

This is the plan for moving a classic Cloud customer onto NEXT Cloud, and the proof that the move is safe. The
tool is in this folder ([README.md](README.md) is its command reference). Environment detail (hosts, secrets,
production counts) is not in this public file; it is in the PR report and the private handbook.

## 1. The shape of the problem

Classic and NEXT are two backends over **one sign-in service and one payment account**:

| | classic | NEXT |
| --- | --- | --- |
| Backend | the `web/` app (`main`), one Postgres | Workers + Durable Objects (`backend/`, the private platform), the VM API (`workers/cmux-vm`) |
| Identity | sign-in service user, teams, memberships | **the same** user, teams, memberships |
| Plan | a subscription row; its plan is mirrored into the sign-in record (`cmuxPlan`), with the operator grant beside it (`cmuxVmPlan`) | reads **the same** sign-in record (`cmuxPlan`, `cmuxNextPlan`, `cmuxVmPlan`) |
| Machine | a `cloud_vms` row and a provider VM | a machine record in the team's Durable Object and a VM API VM |

So most of a customer is not moved at all: it is already on both sides. The work of a migration is (a) copy
the machines, and (b) **prove** that what is shared reads the same on NEXT. The tool therefore has two halves:
a copier (`plan`, `apply`, `rollback`) and checks (`plan`'s billing audit, `cohort`, `verify`, the two proofs).

## 2. Data model mapping

`carried` = already on NEXT through the shared sign-in service, nothing written. `copy` = this tool makes a NEXT
object. `link` = reported, written by NEXT itself later. `not-migrated` = stays on classic, with the reason.

| Classic object | Where | NEXT object | Action | Notes |
| --- | --- | --- | --- | --- |
| User | sign-in service; `hexclave_users` is classic's partial copy | `user_` + sha256(`stack:<project>:<user id>`)[:20] | carried | NEXT makes the record at the first signed-in call (`user.ensure`). Same email, same password, same passkeys, same sessions provider. |
| Personal scope | `owner_team_id` = the user id, or the user's one-member team | personal team `team_` + sha256(`personal:<NEXT user id>`)[:20] | carried | `plan.ts classifyVm` decides personal or shared; an unclear owner is `needs-decision`, never a guess. |
| Team, membership | sign-in service; `hexclave_teams`, `hexclave_team_memberships` | `team_` + sha256(`stack-team:<project>:<team id>`)[:20], same members | carried | NEXT mirrors teams by webhook and repairs on read. |
| Paid plan (subscription) | `stripe_subscriptions` → mirrored to `cmuxPlan` | plan limits of the same plan id (`go`, `pro`, `founders`, `team`, `max`) | carried | **No billing write.** The classic subscription stays the one billing record. `entitlement.ts` computes what NEXT must answer; the proofs compare. |
| Operator grant / comp | `admin_plan_grants` → `cmuxVmPlan` | the same value, read the same way (it wins over the subscription, except it never lowers a paid Max) | carried | A grant not applied yet is applied by classic at the person's next sign-in. |
| App Store subscription | `apple_subscriptions` → `cmuxPlan` | plan limits from the mirror | carried (plan) / not-migrated (billing) | The store keeps owning renewals. |
| Payment customer | `stripe_customers` | the team's billing link | link | Report only; NEXT links the customer itself. The migration creates no customer. |
| Machine (running or paused) | `cloud_vms` + provider VM | a NEXT machine in the owner's team, made from a snapshot of the classic VM: same disk, same files, same size | **copy** | Classic keeps its VM, untouched and running. Counts are waived for the import; plan and size limits still apply. |
| Machine (destroyed, failed, provisioning) | `cloud_vms` | none | not-migrated | Nothing to copy; a provisioning one is planned again later. |
| Saved classic snapshots | `cloud_vm_snapshot_requests` | none | not-migrated | The copy carries the machine's current state. |
| Public URLs, custom domains | `cloud_vm_publications`, `cloud_vm_domains` | none | not-migrated | They route to the classic VM and keep working there. Publish again on NEXT. |
| Mac tunnels | `cloud_vm_tunnels` | none | not-migrated | NEXT enrolls its own devices. |
| API keys, route tokens | `coderouter_api_keys`, `coderouter_route_tokens` | none | not-migrated | Stored as hashes; they stay valid on classic. |
| Run history, transcripts | `runs`, `vault_sessions` | none | not-migrated | Stay readable on classic. |

## 3. What a customer must still have after the migration

Each line is a check in a proof, not a promise.

1. **Sign-in.** The same credentials sign in to classic and to NEXT; the NEXT user and team ids are the derived
   ones. (`account-proof.ts`: `classic.signin`, `next.signin`.)
2. **The paid plan.** NEXT answers the plan id that `entitlement.ts` computes from the sign-in record: for a
   subscriber, for a comp grant, and "no paid plan" for a free account. (`next.plan.*`.)
3. **Machines and files.** Every running or paused machine has a NEXT copy that starts, is in the owner's machine
   list, and holds the same file content. (`migrate`; `staging-proof.ts` for a team-owned machine.)
4. **Classic keeps working.** The classic machine is still there, running, with its file. (`classic.untouched`.)
5. **No double charge.** After the migration the account's billing facts are byte-equal to before: the plan
   mirror, classic's plan answer and its source, and no payment method or plan newly attached on NEXT.
   (`billing.before` / `billing.unchanged`.) The plan audit refuses the states that already charge twice.
6. **New people are not blocked.** A person who signs up after a migration reaches both sides and can upgrade.
   (`new_user.*`.)
7. **Undo.** Rollback removes the NEXT copy and nothing else; a second rollback sends nothing. (`rollback`.)

What does **not** come along, and must be told to the customer before their migration: public URLs and custom
domains (publish again), API keys and route tokens (make new ones), Mac tunnels (enroll again), saved snapshots,
run history and transcripts (stay on classic).

## 4. The migration, per account

Every step is per subject (`--user` or `--team`), idempotent, resumable, and a dry run unless told otherwise.

1. **`cohort`** (once, and again before each wave): plans every subject and prints counts only. It must end with
   `covered`: no value without a rule, no subject that failed to plan. Its `readiness` row says how many subjects
   can be copied now, how many need a decision, and how many have a billing blocker.
2. **`plan --user ID --read-sign-in-record`**: reads classic inside a READ ONLY transaction (SELECT-only guard,
   host allowlist) and writes `plan.json` + `plan.md`: every object with its action and reason, and the billing
   audit. Classic's database copy of the sign-in record misses accounts it has not seen, so the flag reads the
   record itself (one GET); without it such an account's expected plan is `unknown`, never `none`.
3. **Review the plan.** `needs-decision` entries and billing `blocker` findings stop here.
4. **`apply --dry-run`**, then **`apply`**: one idempotent request per machine to the platform's internal
   migration route; the ledger records each step. `apply` refuses a plan with a billing blocker. A re-run sends
   nothing for what is done and resumes what is not.
5. **`verify`**: the ledger against what NEXT holds.
6. **`rollback`** (any time): deletes the NEXT copies the ledger lists, by their classic labels only.

### Billing rules

- The migration creates no customer, no subscription, no invoice and no charge, on either side.
- A classic plan already gives NEXT its limits where billing plans count, so a migrated subscriber must not be
  sold a second plan for the same thing. The audit reports `holds_classic_and_next_subscription`.
- Blockers (resolve before `apply`): `double_charge_same_family` (two live subscriptions of one plan family
  today), `paid_subscription_not_mirrored` (a live subscription the sign-in record does not show: NEXT would show
  no plan), `unknown_plan_id` (a live plan NEXT has no limits for), `sign_in_record_not_in_mirror` for a paying
  subject (classic's database has no copy of its sign-in record, so the plan is unknown: plan it again with
  `--read-sign-in-record`).
- Where only operator grants count on NEXT (production today), a subscriber's plan is **not** visible on NEXT yet
  (`needs_billing_plans_on`). Turning that on is the go-live switch of this migration and is an operator
  decision, not part of this tool.

## 5. Safety

- **Classic is read only.** One READ ONLY transaction per read; only `SELECT` passes the guard; the database
  host must be on an allowlist; a production read needs an explicit flag and is still read only.
- **A copy, never a move.** No classic VM is stopped, resized, deleted or changed. The snapshot is made by the
  platform through the VM API's classic import, which is granted to the staging platform only.
- **Only labelled objects are deleted.** Rollback deletes imports that carry the classic labels of its ledger.
- **The proofs make their own accounts** (`migration-test-<label>` in the email and the name), run on staging
  origins only (`account-proof.ts` refuses a production host and a production sign-in project), buy with
  test-mode checkout or a comp grant only, and tear down only what their state file lists.
- **The cohort report holds no id, email, name or host**: counts, plan ids, statuses and reason classes.

## 6. Rollback plan

| When | What | How |
| --- | --- | --- |
| Before `apply` | nothing was written | discard the plan |
| `apply` failed part way | some machines copied | run `apply` again (resumes), or `rollback --ledger` |
| After `apply`, customer unhappy | NEXT copies exist; classic unchanged | `rollback --ledger`, `verify` shows `absent`; the customer keeps using classic as before |
| A whole wave | per-account ledgers | `rollback` each ledger; ledgers are append-only, so the order does not matter |
| Billing | nothing to roll back | the migration wrote no billing state |
| Go-live switch (billing plans count on NEXT) | a deployment setting | turn it off: NEXT again shows operator grants only; classic is unaffected |

Classic stays the system of record until a customer's classic machines are retired, which is a later, separate,
explicit step that this tool does not do.

## 7. Verification

| Layer | What | Where |
| --- | --- | --- |
| Unit | planner, ledger, apply/rollback state machine, read-only guard, plan-id rules, billing audit, cohort, proof verdict | `*.test.ts` in this folder |
| Integration | the CLI against a fixture; the apply/rollback protocol against a fake platform; stress | `classic-migrate.test.ts`, `stress.test.ts` |
| Cohort | every real account shape, counts only, read only | `main.ts cohort` (staging, then production with `--allow-production-read`) |
| End to end, machines | user and team machine copy, rollback | `staging-proof.ts` |
| End to end, account | section 3, with new tagged accounts | `account-proof.ts` |

The copy step (`migrate`, `rollback`) needs the staging platform's internal token; a run without it reports those
checks `NOT RUN` and its first line says `NOT verified end to end`.

## 8. Open decisions before a production wave

1. Machines whose owner team is unclear (`needs-decision`): decide personal or team for each class.
2. The go-live switch: when billing plans count on NEXT in production.
3. Subscribers who also bought a NEXT plan: which one is kept.
4. Customer notice for what does not come along (section 3).
5. Size and plan limits: a classic machine larger than its NEXT plan allows is refused by the platform at import;
   the cohort lists the sizes to copy so the limits can be checked first.
