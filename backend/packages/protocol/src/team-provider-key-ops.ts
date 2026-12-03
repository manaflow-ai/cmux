import { Schema } from "effect"
import { def, mutationErrors, type CloudOpDef } from "./op-def.ts"
import { TeamId, UserId } from "./schemas.ts"

/**
 * Team sandbox provider keys (bring your own key): an owner or admin stores the team's own E2B,
 * Daytona or Freestyle API key, and the team's hand sandboxes run on that account (its credits)
 * instead of the deployment's. The secret travels only in the `team.provider_key.set` request:
 * TeamDO seals it into a side table (as `team.agent_key.set` does) and no op param, event,
 * snapshot, ledger row or read ever holds it.
 */
export const TeamProviderKeyProvider = Schema.Literals(["e2b", "daytona", "freestyle"]).annotate({ identifier: "TeamProviderKeyProvider" })

/** The longest key accepted. */
export const TEAM_PROVIDER_KEY_MAX_BYTES = 4 * 1024

/** One provider's key as members see it; `hint` (its last four characters) only for owners and admins. */
export const TeamProviderKeyState = Schema.Struct({
  provider: TeamProviderKeyProvider,
  set: Schema.Boolean,
  /** Raised by every set and removal. */
  generation: Schema.Int,
  updated_at: Schema.NullOr(Schema.Int),
  updated_by: Schema.NullOr(UserId),
  hint: Schema.NullOr(Schema.String)
}).annotate({ identifier: "TeamProviderKeyState" })

export const TeamProviderKeySet = def({
  name: "team.provider_key.set",
  owner: "cloud:TeamDO",
  class: "mutation",
  risk: "mutate-shared",
  target: "team",
  principals: ["session"],
  params: Schema.Struct({
    provider: TeamProviderKeyProvider,
    secret: Schema.String.check(Schema.isMinLength(8), Schema.isMaxLength(TEAM_PROVIDER_KEY_MAX_BYTES))
  }),
  result: TeamProviderKeyState,
  errors: [...mutationErrors, "team_provider_key.not_configured"],
  docs: "Add or replace the team's own sandbox provider key (owners and admins, in a person's session). The team's sandboxes on that provider run on this key instead of the deployment's. The key is never returned.",
  cli: { path: "team provider-key set", visible: false },
  mcp: { expose: "never", group: "team" }
})

export const TeamProviderKeyRemove = def({
  name: "team.provider_key.remove",
  owner: "cloud:TeamDO",
  class: "mutation",
  risk: "destructive",
  target: "team",
  principals: ["session"],
  params: Schema.Struct({ provider: TeamProviderKeyProvider }),
  result: Schema.Struct({ provider: TeamProviderKeyProvider, removed: Schema.Boolean }),
  errors: mutationErrors,
  docs: "Remove the team's own sandbox provider key (owners and admins). New sandboxes go back to the deployment's key.",
  cli: { path: "team provider-key remove", visible: false },
  mcp: { expose: "never", group: "team" }
})

export const TeamProviderKeyTest = def({
  name: "team.provider_key.test",
  owner: "cloud:TeamDO",
  class: "mutation",
  risk: "send-external",
  target: "team",
  principals: ["session"],
  params: Schema.Struct({ provider: TeamProviderKeyProvider }),
  result: Schema.Struct({ provider: TeamProviderKeyProvider, ok: Schema.Boolean, status: Schema.NullOr(Schema.Int), message: Schema.String }),
  errors: mutationErrors,
  docs: "Check the team's stored key with one read-only call to the provider (owners and admins). Says whether the provider accepted it, never the key.",
  cli: { path: "team provider-key test", visible: false },
  mcp: { expose: "never", group: "team" }
})

export const TeamProviderKeyStatus = def({
  name: "team.provider_key.status",
  owner: "cloud:TeamDO",
  class: "read",
  risk: "read",
  target: "team",
  principals: ["session"],
  params: Schema.Struct({ team: Schema.optionalKey(TeamId) }),
  result: Schema.Struct({ team: TeamId, can_manage: Schema.Boolean, providers: Schema.Array(TeamProviderKeyState) }),
  errors: ["auth.unauthenticated", "auth.forbidden"],
  docs: "Whether the team has its own key for each sandbox provider (members). Never returns a key.",
  cli: { path: "team provider-key status", visible: false },
  mcp: { expose: "never", group: "team" }
})

export const teamProviderKeyOps = [TeamProviderKeySet, TeamProviderKeyRemove, TeamProviderKeyTest, TeamProviderKeyStatus] as const

/** TeamDO's own audit record of a set, replace or removal (never the key). */
export const teamProviderKeyInternalOps: ReadonlyArray<CloudOpDef> = [
  {
    name: "team.provider_key.audit",
    owner: "cloud:TeamDO",
    class: "mutation",
    risk: "mutate-shared",
    target: "team",
    principals: ["system"],
    params: Schema.Struct({
      action: Schema.Literals(["set", "replaced", "removed"]),
      provider: TeamProviderKeyProvider,
      generation: Schema.Int,
      by: Schema.String
    }),
    result: Schema.Unknown,
    errors: [],
    docs: "Internal: an owner or admin set, replaced or removed a team sandbox provider key; audit only.",
    cli: { path: "", visible: false },
    mcp: { expose: "never", group: "internal" }
  } as CloudOpDef
]
