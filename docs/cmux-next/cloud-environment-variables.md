# Where a Cloud environment's variables and secrets are stored

Covers Settings > Accounts > Cloud Environments and the composer's Environment editor. Paths below are in
`manaflow-ai/cmux-platform` unless they name this repo.

## The path

| Step | What carries the value |
|---|---|
| Settings card (`webviews/src/pages/settings/components/CloudEnvironmentsCard.tsx`) | `cloud.environment.set {env: [{name, value} \| {name, secret}]}` through the Cloud app server (`first-party-apps/cloud/server/src/ops/environment.rs`), which checks the shape and forwards it. |
| Composer's editor (`webviews/src/pages/cloud/EnvironmentSheet.tsx`) | `/v1/cloud-environments` through the daemon (`cmux-tui-cloud-conversations`). Secret values are write-only there. |
| Platform API (`src/server/cloud/Ops.ts`) | An environment in the caller's REST scope, or a person's create, is written to the REST store (`src/server/cloud/EnvironmentWrites.ts`). Anything else goes to the team's CloudDO (`src/server/cloud/domain/Environment.ts`). |
| REST store | One record per environment in the team's `TeamMachinesObject` Durable Object (`src/server/environments/CloudEnvironments.ts`). |
| CloudDO | One private `environment` row in the team's CloudDO SQLite. |
| VM | REST store: the values reach the machine on stdin and land in a 0600 `~/.config/cmux/machine.env` (`src/server/environments/Guest.ts`). CloudDO: the build or boot script writes `/etc/profile.d/cmux-environment.sh` (0600) (`src/server/cloud-env/build-script.ts`). |

No AWS Secrets Manager is involved. Azure is involved only for secrets with hosts (see below).

## At rest

- **Variables** are stored in the clear in both stores until https://github.com/manaflow-ai/cmux-platform/pull/2723
  merges and deploys (https://github.com/manaflow-ai/cmux/pull/66912 is this repo's side). From then on they are sealed. The key is the deployment's environment keyring
  `ENVIRONMENT_SECRETS_KEK`, a Worker secret that `.github/workflows/worker-keys.yml` puts. Values are AES-256-GCM
  with a fresh data key per seal, and the AAD binds each one to its team, environment and name
  (`src/server/crypto/Envelope.ts`).
  - In the REST store, the whole list is one envelope in `env_vars_sealed`, and the stored `env_vars` is empty
    (`src/server/environments/VariableSealing.ts`).
  - In CloudDO, each value in the row is an envelope and the row has `values_sealed: true`
    (`src/server/cloud/EnvironmentValues.ts`).
  - A record saved before then still reads, and its next save seals it. With the keyring rotated, old envelopes
    still open until their key is removed.
- **Secrets** (the composer editor's Secrets section) are sealed the same way (`SecretSealer.ts`). With
  `VAULT_EDGE_GRANTS_ENABLED` they are also kept in the cmux vault, which runs on Azure Container Apps, and the
  platform drops its own copy (`src/server/vault/EnvironmentVault.ts`). A secret's value never enters the machine.
  The egress edge adds it as a header toward its hosts only.
  - Development and staging use the vault, over a private route only (the vault has no public address).
    Production has no vault configured yet, so its secrets stay sealed in the platform's own stores.
- **The Vitess read model** (`cloud_environments`) holds no spec and no values.

## In answers, events and logs

- Variable values are answered only to members of the environment's scope (the editor shows them for editing).
  Secret values are never answered.
- CloudDO used to send `cloud.environment.set`'s params, values included, to every team subscriber. It also kept
  them in its event table and kept the answer in its request ledger. Those copies now hold names only
  (`src/server/cloud/EnvironmentRedact.ts`). Copies kept from before are rewritten the next time the object wakes.
- The Worker logs only the names, hosts and actor of secret changes, never a value. Request logs keep path words
  only (`src/server/RequestLog.ts`).
- On the Mac, no log, disk cache or telemetry holds a value. A web swap's `sessionStorage` hand-off skips both
  editors' fields (`data-cmux-sensitive`, `webviews/src/pages/shared/swapHandoff.ts`).

## Still in the clear

- A variable's value is written to the machine for every process there to read. That is what a variable is for.
  A key belongs in a secret sent to its hosts, so both stores refuse a key-shaped name (`*_TOKEN`, `*_API_KEY`, ...)
  as a plain variable.
- A CloudDO build or cold boot passes the values inside the provider exec command (over TLS to the provider).
  The REST store's machines get them on stdin.
