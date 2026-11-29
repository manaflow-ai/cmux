# iOS E2E gate

[.github/workflows/ios-e2e.yml](../../.github/workflows/ios-e2e.yml) builds the
Mac app and iOS simulator app on one macOS runner while a Blacksmith Linux
runner serves a fresh per-run backend. The apps sign into the CI Stack account,
pair, are forced to Iroh relay-only transport through the per-run relay, and
run the six-step streamed-terminal driver in
[scripts/e2e/README.md](../../scripts/e2e/README.md).

## Topology

```
                      GitHub Actions run (environment ios-e2e, OIDC)
  route (Linux) --+---------------------------------+
                  |                                 |
     backend (Linux, tag:e2e-backend)     mac-ios-e2e (macOS, tag:ci)
     iroh-v2 + presence (workerd),        builds Mac + iOS apps,
     Postgres, iroh-relay                 fresh simulator, 6 steps
                  ^                                 |
                  +-- HTTPS :8443 iroh-v2 ----------+
                  +-- HTTPS :8444 presence ---------+
                  +-- HTTPS :10000 relay (terminal) +
                  +-- SSH :22 as runner (release) --+
```

The Mac and simulator share the runner's operating system. Their terminal
traffic is forced relay-only, so it rides the per-run relay and local
networking cannot turn this into a direct-path test.

## Job graph

| Job | Runner | Timeout | Does |
| --- | --- | --- | --- |
| `route` | Linux | 5m | Chooses `run_e2e`, `run_clients` (false for a `backend_only` dispatch) and the app tag. |
| `backend` | Linux (`LINUX_RUNNER`) | 150m | Starts the per-run backend ([Per-run backend](#per-run-backend)), then holds until the macOS job releases it. |
| `mac-ios-e2e` | macOS (Blacksmith: the `RUNNER_POOLS` `macos_26` member when it is a Blacksmith label, else `blacksmith-6vcpu-macos-26`) | 120m | Waits for the backend, then runs the cmux NEXT pair-e2e rig's terminal leg (`scripts/ci/cmux-next-ios-sim.sh pair-e2e terminal`): it builds the tagged DEBUG Mac app and the cmux-next-ios phone app, pairs them by the Mac's dev auto-approve, and runs the six terminal steps from the phone (echo round trip, burst, alternate screen, Ctrl-C, replay after a relaunch, input after it), each checked on the phone's screen rows and on the Mac. Uploads the summary and the leg's screens, and releases the backend. Since #42780 removed the iroh phone listener the legacy `ios/` app and `scripts/e2e/ios-e2e-run.sh` no longer pair, so the job no longer drives them; the backend's iroh-v2 and presence origins are read only by that legacy app. |
| `ios-e2e-status` | Linux | 5m | Always-run aggregate that reports the routed conclusion. |

`backend` and `mac-ios-e2e` start together after `route`. The macOS job does
not `needs: backend`, because the backend must stay alive for it; it polls the
backend's health endpoints right before sign-in, by which time the app builds
have hidden the backend's start-up. Pull requests into `feat-cmux-next` run
the workflow (Leo, 2026-11-14: "ios e2e yes on feat next"), and
`workflow_dispatch` still runs it on any allowed branch. On a pull request,
`route` skips the Mac job when the diff only touches prose and images
(`*.md`, `docs/`, `plans/`, `release-notes/`, `images/`, `art/`).
Until the federated identity admits `pull_request` runs
([Secrets and tailnet identity](#secrets-and-tailnet-identity)), `route` also
skips the backend and Mac jobs on every pull request unless the repository
variable `IOS_E2E_PR_TAILNET` is `true`: without it every PR run's tailnet
join was refused 403 and every PR into `feat-cmux-next` went red (since
#42973). Dispatch the workflow to run the lane meanwhile.

## Per-run backend

[scripts/e2e/backend-up.sh](../../scripts/e2e/backend-up.sh) runs only the
services on the path under test:

| Service | Why the path needs it | Origin |
| --- | --- | --- |
| `workers/iroh-v2` (`TeamControl`, `UserUsage` Durable Objects) | API tickets, challenges, device registration, directory/advertise, relay credentials | `https://<name>:8443` |
| `workers/presence` (`TeamPresence`, `AccountControlPlane`, `WorkspacePresence`) | Heartbeat, subscribe, reply relay | `https://<name>:8444` |
| `iroh-relay` 1.0.2 (n0 release, SHA-256 pinned) | The relay-only terminal path | `https://<name>:10000` |
| Postgres 16 | iroh-v2's endpoint ownership tables | runner-local |

Nothing is built. Both Workers run in local workerd (`wrangler dev`), so their
Durable Object state starts empty every run and nothing is deployed to
Cloudflare. Nothing is reachable from the internet: the services listen on
loopback, and a TLS front listens only on the runner's tailnet address.

### TLS

Every origin's host is one fixed name, `cmux-e2e-backend.tail137216.ts.net`
(`<name>` above). The apps accept only `https` origins, and the iOS Iroh
client checks relay TLS against built-in public roots (`iroh-ffi`
`src/relay_tls.rs`), so a private CA cannot serve the relay. A Tailscale
certificate for each run's own hostname took 37 s per run and would exhaust
Let's Encrypt's 50 new certificates per week for the tailnet domain (`ts.net`
is on the Public Suffix List).

So the name's publicly trusted certificate is issued once, about every 60
days, and stored in the `ios-e2e` environment as `CMUX_E2E_TLS_CERT` and
`CMUX_E2E_TLS_KEY`. No tailnet node keeps the name. The macOS runner maps it in
`/etc/hosts` to this run's backend runner (`backend-env.sh hosts`); the
simulator shares that resolver. The backend maps it to loopback for Postgres.
[scripts/e2e/tls-forward.mjs](../../scripts/e2e/tls-forward.mjs) terminates TLS
and forwards bytes, so WebSockets and the relay protocol pass through
unchanged. Postgres serves the same certificate, so iroh-v2's verified-TLS
connection needs no test-only switch in product code.

### Renewing the backend certificate

`backend-up.sh` warns when the certificate has fewer than 21 days left and
fails the run at 7. Renew from a cmuxterm-hq checkout with tsadmin access:

```bash
./scripts/ios-e2e-backend-cert.sh
```

It creates the `cmux-e2e-backend` node for a moment with a one-use,
ephemeral, 10-minute `tag:e2e-backend` key, runs `tailscale cert`, stores the
result in the environment, and always revokes the key, logs the node out,
stops its daemon and deletes its temp directory.

The relay is the upstream server that `manaflow-ai/cmux-relay` wraps, without
cmux-relay's credential check (that repository tests it). iroh-v2 signs relay
credentials with a key minted for the run, so no production relay key reaches
CI and relay key rotation cannot break the lane. The real relay fleet is not
exercised here.

`web/` is not started. Sign-in goes to Stack Auth directly and the Mac mints
the attach URL locally. The apps' web side paths (device registry, push, What's
New, the Mac compatibility policy, the legacy broker for older iOS clients) use
shared staging through `CMUX_DEV_BACKEND_MODE=local` and
`CMUX_DEV_API_BASE_URL`.

[scripts/e2e/backend-env.sh](../../scripts/e2e/backend-env.sh) `env` sets
`CMUX_IROH_V2_BASE_URL`, `CMUX_IROH_V2_ENVIRONMENT`, `CMUX_IROH_V2_FORCE_RELAY`
and `CMUX_PRESENCE_BASE_URL`; the reload scripts bake them into both apps, and
the Mac's presence origin is also written to its `presenceServiceURL` default.

Speed: sparse checkout of the three paths the backend runs; no certificate
issuance and no Tailscale Serve; Bun's package
cache restored with `actions/cache` (Blacksmith-backed); both installs and the
Postgres image pull run in parallel; the relay tarball is cached; Postgres runs
without fsync; both Workers, the relay and Postgres start concurrently and each
readiness poll ticks every 200 ms. The step summary of `Start per-run backend`
lists every phase's time since start.

Cache safety: the backend job holds the Stack server key, so it never runs
code from a cache another branch could write. Blacksmith sticky disks are not
used because their keys are repository-wide. `actions/cache` entries are
branch-scoped (a run reads its own ref's and the default branch's), `bun
install --frozen-lockfile` checks packages against the lockfile's integrity
hashes, and the relay tarball's SHA-256 is verified on every run, cache hit or
not.

```bash
gh workflow run ios-e2e.yml --repo manaflow-ai/cmux --ref <branch> -f backend_only=true
```

## Secrets and tailnet identity

A dispatch needs write access. A pull request runs the secret-fenced jobs
only when its head branch is in this repository; a fork PR is a neutral
skip. Both jobs
that join the tailnet or read a secret run in the GitHub environment
`ios-e2e`; its deployment branch policy is the allow-list of branches that may
run it.

No stored Tailscale secret is used. Jobs join with GitHub OIDC against the
federated identity "cmux iOS E2E protected manual runs", which trusts only
this repository, `.github/workflows/ios-e2e.yml`, `workflow_dispatch`, and the
`ios-e2e` environment. It has the `auth_keys` scope and `tag:ci`, which owns
`tag:e2e-backend`. Pull-request runs need that identity and the environment's
branch policy to admit the `pull_request` event as well. The workflow reads its client ID and audience from the
repository variables `TS_E2E_OIDC_CLIENT_ID` and `TS_E2E_OIDC_AUDIENCE`.

| Secret | Scope | Job | Purpose |
| --- | --- | --- | --- |
| `CMUX_E2E_STACK_PROJECT_ID` / `CMUX_E2E_STACK_PUBLISHABLE_KEY` / `CMUX_E2E_STACK_SERVER_KEY` | environment `ios-e2e` | `backend` | The dev Stack project of the CI account; the Workers verify the apps' tokens against it. |
| `CMUX_E2E_TLS_CERT` / `CMUX_E2E_TLS_KEY` | environment `ios-e2e` | `backend` | Certificate chain and key for the backend's fixed name ([TLS](#tls)). Its key can only impersonate that name, which no real service uses. |
| `CMUX_DOGFOOD_STACK_EMAIL` / `CMUX_DOGFOOD_STACK_PASSWORD` | repository | `mac-ios-e2e` | The CI Stack account both apps sign into. |

## Runners that already run Tailscale

Both jobs join the tailnet as ephemeral CI nodes and log out at the end, so
they must run on ephemeral runners (the macOS job is pinned to Blacksmith
labels; `MACOS_RUNNER_IOS` names fleet Macs and is not read here). On a host that already runs Tailscale, such as a
self-hosted fleet Mac mini, the join would re-register that host's own node
under the CI tag, and the logout would drop the host from the tailnet. Each job
therefore runs `scripts/e2e/require-fresh-tailnet-host.sh` first and fails,
labeled `[infra-preflight]`, if it finds a `tailscaled`, the Tailscale app or
a running backend.

Moving the macOS job to fleet minis (for warm DerivedData) needs a second,
isolated client, not the action: a userspace `tailscaled` with its own socket
and state directory joined as the CI tag, a loopback forwarder per backend
port through `tailscale --socket=<sock> nc`, and the backend name mapped to
127.0.0.1. The host's own node and routes stay untouched. Everything here is
one tailnet, so the address collisions of running two tailnets on one host do
not arise.

## Tailscale ACL requirements

The policy is cmuxterm-hq `skills/infra/tsadmin/acl.manaflow.hujson`, with a
policy test for each rule:

- `tag:ci` to `tag:e2e-backend` on TCP 8443, 8444 and 10000. The relay has no
  authentication of its own, so this rule is its access control. Postgres and
  the local Worker and relay ports stay closed.
- `tag:ci` to `tag:e2e-backend` on TCP 22, with Tailscale SSH for `runner`
  only, to release the backend's hold. The backend fails early unless it runs
  as `runner`, and it cannot SSH anywhere.
- No access to the shared dev VM is needed.

The relay-only setting is enforced in both app configurations:

- Mac defaults: `cmux.iroh.debug.transport-mode=relayOnly` and
  `cmux.iroh.v2.force-relay=true`.
- iOS simulator defaults: `cmux.iroh.debug.transport-mode=relayOnly` and
  `cmux.iroh.v2.config.CMUX_IROH_V2_FORCE_RELAY=1`.

The workflow reads both values back before pairing and after launch. The E2E
driver also asserts the tagged Mac socket and simulator rendering for every
terminal step.

## Infra-preflight failure labeling

Tailnet join, backend start-up, backend serving, missing runner tools,
simulator boot, and cleanup failures emit `[infra-preflight]` when the failure
is outside the product path. A driver failure ends with `E2E FAIL step=<id>`
and is treated as a product-path result. Evidence is uploaded with three-day
retention on every run.

## Promotion plan

1. Run the workflow manually with the final ACL and confirm one complete
   relay-only pass, including the uploaded evidence artifact.
2. Done: `route` skips the Mac job for prose-only diffs while
   `ios-e2e-status` still concludes. A finer split through
   `scripts/ci/detect_ci_change_areas.py` is still open.
3. Done for `feat-cmux-next`: the `pull_request` trigger is on. Requiring
   `ios-e2e-status` in branch protection waits for a stable pass rate.

Dictionary: **Tailscale SSH** means SSH authorization supplied by the
Tailscale ACL and node identity instead of a private key; **TLS front** means
the process that holds the certificate and forwards decrypted bytes to a
loopback service; **OIDC
identity** means a Tailscale credential GitHub proves with a short-lived
signed token, so no long-lived secret is stored; **relay-only**
means Iroh is prevented from selecting a direct peer path; **aggregate** means
the one always-run check that represents conditional jobs; **shadow** means a
check runs for measurement before branch protection requires it.
