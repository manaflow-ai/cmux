## Why

Leo asked:

> based on our pricing for cmux max and cmux teams and stuff cna u figure out whats reasonable if a team of 8 people wants to pay us $800/mo for example in terms of compute and tiers… ideally they have all vms unlocked but up to 40 VMs total but capped at a certain amount right

## What changed

- Added the stable `team-8-800` operator preset for eight seats at $800/month.
- Preserved the established 40-VM, 320-vCPU, 640-GB pool, and 32-vCPU/64-GB per-VM limits.
- Added strict admin request parsing for `{ teamId, preset }` while keeping raw override and clear requests unchanged.
- Kept the price and label in server-only metadata.

## Verification

- `SKIP_ENV_VALIDATION=1 bun test web/tests/team-entitlement-override.test.ts`
- `bun run lint -- services/admin/teamEntitlements.ts app/api/admin/teams/entitlements/route.ts tests/team-entitlement-override.test.ts`
- `bun run lint:complexity`
- `python3 scripts/verify-local.py`

This changes classic frozen web paths and needs the `classic-migration` label.

🤖 Generated with [Codex](https://openai.com/codex)

Agent session: [agent session](https://cmux.com/deeplink/agent?id=aid-b3b613f7132fc31e5167&model=gpt-6.2-sol)
