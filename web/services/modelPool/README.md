# Hosted model pool gateway

The dashboard and `/api/subrouter/accounts` use the signed-in Stack access
token to exchange a Stack team for a deterministic tenant on hosted model pool gateway.
The Go service verifies the token and team membership. The trusted web broker
also enforces the team allowlist, Stack permissions, and hosted cutover gate
before it requests a capability-scoped tenant key. Direct client exchange is
rejected. The web app stores no tenant keys and needs no model pool gateway admin token
or database row.

`SUBROUTER_HOSTED_URL` selects the hosted service and has no default. The
former `sr.cmux.com` and `staging.sr.cmux.com` deployments were retired on
2026-09-30. Without the variable the hosted client reports itself as not
configured and makes no request: the dashboard shows the shared-accounts
"not configured" notice and the `/api/subrouter/*` routes answer 503.

`/api/cli/config` publishes the same-origin `/api/subrouter/exchange` broker
for native clients. `SUBROUTER_STACK_TENANT_DELETE_TOKEN` authenticates the
web broker to hosted model pool gateway for both exchange and tenant retirement.

The legacy `subrouter_tenants` table remains a cutover gate, recovery map, and
retirement map until every pre-hosted tenant has moved. A mapped team cannot
use the hosted control plane until the migration operator verifies its copy
and records `hosted_ready_at`. Run the operator from the worktree root in three
explicit phases:

```sh
bun --cwd web model-pool:migrate-legacy production
bun --cwd web model-pool:migrate-legacy production --apply
bun --cwd web model-pool:migrate-legacy production --apply --finalize-source
```

The first command reads and prints only DB identifiers. `--apply` stages a
credential-safe copy without changing legacy traffic. `--finalize-source`
persists a durable finalization marker, refreshes and atomically activates the
hosted copy, quiesces the legacy source, then opens the hosted gate. model pool gateway
v0.1.54 returns its completed receipt for an identical retry, so rerun the same
finalization command after an interrupted gate write. The operator derives
destination tenant keys from short-lived Stack impersonation sessions and
revokes each session without logging tokens or keys.

The legacy model pool gateway (`subrouter.cmux.dev`) is being retired. Account deletion
no longer calls it: it deletes hosted tenants and the local legacy mapping rows
before removing the Stack user. Retiring the legacy worker revokes every legacy
tenant key. `SUBROUTER_BASE_URL` and `SUBROUTER_ADMIN_TOKEN` are read only by
the migration script above and can be removed from deployments.

## Capacity and session contract

Hosted model pool gateway owns provider-account placement and capacity failover. The
cmux broker must keep the following boundary intact:

- A model request must carry one stable session or conversation identity for
  every turn. Native clients should send `X-Subrouter-Session` with the
  provider thread or conversation ID; a new chat gets a new value, while a
  resume or fork keeps the parent identity according to the client protocol.
- The hosted proxy is responsible for classifying provider quota and capacity
  signals, including failures embedded in an otherwise successful SSE or
  WebSocket response. It should retry before output is visible, mark the
  exhausted account, and select another eligible account without changing the
  requested model silently.
- A lease holder reports a quota response as `rate_limited` through the lease
  event endpoint. The cmux routes intentionally expose that existing outcome
  rather than inventing a new outcome name; hosted model pool gateway uses it to update
  account and model-pool cooldown state.
- Requests that have already emitted model output must not be replayed by the
  cmux broker. The client can reconnect or start the next turn, but replaying a
  partial turn would duplicate tool calls or assistant output.

The hosted deployment must therefore be upgraded before clients rely on this
behavior. A useful smoke test is to send a controlled `server_is_overloaded`
or quota event through both the SSE and WebSocket transports and verify that
the first account is cooled, the same session is routed to a different
eligible account, and no capacity error reaches the client. Keep the
`x-coderouter-request-id` or equivalent request ID alongside the model pool gateway
session ID so cmux can show which account and fallback decision served a turn.
