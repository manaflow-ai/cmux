import { Schema } from "effect"
import { IntegrationProvider, RepoPattern } from "./integrations.ts"
import { isPattern } from "./json-checks.ts"

/**
 * Team policy (spec/enterprise.md section 4): one typed record per team,
 * owned by TeamDO. Each key is absent (the product default applies and the
 * user decides) or a PolicyValue: `enforced` (owners refuse violating ops,
 * clients show the key as managed) or `default` (replaces the product default,
 * users may still change it).
 */
export const PolicyMode = Schema.Literals(["enforced", "default"]).annotate({ identifier: "PolicyMode" })

const policyValue = <S extends Schema.Top>(value: S) => Schema.Struct({ value, mode: PolicyMode })

const Int = Schema.Number.check(Schema.isInt())
const intBetween = (min: number, max: number) => Int.check(Schema.isGreaterThanOrEqualTo(min), Schema.isLessThanOrEqualTo(max))
const AppId = Schema.String.check(Schema.isMinLength(1), Schema.isMaxLength(200))
const Version = Schema.String.check(isPattern(/^[0-9]+(\.[0-9]+){0,3}$/))

/** A cmux.json key path, as the settings catalog names it (`ui.animationSpeed`). */
const SettingPath = Schema.String.check(isPattern(/^[a-z][A-Za-z0-9]*(\.[A-Za-z0-9-]+)+$/), Schema.isMaxLength(200))
const DeviceSetting = Schema.Struct({ value: Schema.Unknown, mode: PolicyMode })

/** Product maximums: a team may only shorten these retention periods (D19). */
export const RETENTION_MAX = { cuaEventsDays: 30, cuaFramesDays: 7 } as const
/** Audit retention may only lengthen above this floor. */
export const AUDIT_RETENTION_MIN_DAYS = 365

/**
 * Link services a policy or grant may give (FINDER-FS): unique, and `daemon` only together with `ssh`.
 * CloudDO's per-machine grants use the same rule (cloudServicesProblem).
 */
export const cloudServicesProblem = (services: ReadonlyArray<string>): string | undefined => {
  if (new Set(services).size !== services.length) return "services must be unique"
  if (services.includes("daemon") && !services.includes("ssh")) return "daemon (files and commands) requires ssh on the same machine"
  return undefined
}
export const CloudConnectServices = Schema.Array(Schema.Literals(["daemon", "ssh"]))
  .check(Schema.isMaxLength(2), Schema.makeFilter((services: ReadonlyArray<string>) => cloudServicesProblem(services) ?? true))
  .annotate({ identifier: "CloudConnectServices" })

/** cmux-vm's egress presets (workers/cmux-vm/src/egress-allowlist.ts EGRESS_PRESETS); cmux-vm refuses any other. */
export const EGRESS_PRESET_IDS = ["anthropic", "openai", "openrouter", "opencode", "github", "npm", "pypi", "rust"] as const
/** An exact DNS name whose last label has a letter: never an IP address, a wildcard or a bare label. */
const EgressDomain = Schema.String.check(
  isPattern(/^(?=.{1,253}$)[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)*\.[a-z0-9-]*[a-z][a-z0-9-]*$/)
)
export const TeamEgress = Schema.Struct({
  mode: Schema.Literals(["full", "allowlist", "none"]),
  presets: Schema.optionalKey(Schema.Array(Schema.Literals(EGRESS_PRESET_IDS)).check(Schema.isMaxLength(16))),
  domains: Schema.optionalKey(Schema.Array(EgressDomain).check(Schema.isMaxLength(48)))
}).annotate({ identifier: "TeamEgress" })
const ProviderId = Schema.String.check(isPattern(/^(cmux|byoc:[A-Za-z0-9._-]{1,100})$/))
const RegionId = Schema.String.check(isPattern(/^[a-z0-9][a-z0-9-]{0,62}$/))
const AgentHarnessId = Schema.String.check(isPattern(/^[a-z0-9][a-z0-9._-]{0,62}$/))
const ModelPattern = Schema.String.check(isPattern(/^[A-Za-z0-9][A-Za-z0-9._:/@-]{0,198}\*?$/))
const FolderGlob = Schema.String.check(Schema.isMinLength(1), Schema.isMaxLength(500), isPattern(/^(~|\/)/))

/** The value schema of every policy key, by dotted key. */
export const policyKeySchemas = {
  // Same values as TeamIntegrationPolicy (integrations.ts), which ConnectionDO enforces as TeamDO's projection.
  "github.repoScope": Schema.Literals(["linking_user_repos", "installation"]),
  "github.requireOrgAdmin": Schema.Boolean,
  /** Extra limit on repositories: a list (empty = no extra limit), or "none" to deny every repository. */
  "github.repoAllowList": Schema.Union([Schema.Literal("none"), Schema.Array(RepoPattern).check(Schema.isMaxLength(500))]),
  /** Installation tokens from POST /v1/integrations/github/token may carry `workflows: write` (edit .github/workflows). */
  "github.allowWorkflows": Schema.Boolean,
  /** Personal Mac GitHub login proxying is allowed for this team (default true; set false to centrally disable). */
  "github.allowPersonalLoginProxy": Schema.Boolean,
  "integrations.allowedProviders": Schema.Union([Schema.Literal("all"), Schema.Array(IntegrationProvider)]),
  "mcp.server": Schema.Literals(["user_choice", "disabled"]),
  "mcp.remoteTransport": Schema.Boolean,
  "apps.install": Schema.Literals(["any", "allow_list", "disabled"]),
  "apps.allowedTiers": Schema.Array(Schema.Literals(["first-party", "verified", "community", "unverified"])),
  "apps.allowList": Schema.Array(AppId).check(Schema.isMaxLength(500)),
  "apps.forcedInstalls": Schema.Array(AppId).check(Schema.isMaxLength(100)),
  "computerUse.allowed": Schema.Boolean,
  "browserAutomation.rawCdp": Schema.Boolean,
  "cloud.sandboxes": Schema.Boolean,
  /**
   * The `cmux link` services team members may dial on team Cloud machines (decision CLOUD-CONNECT-ACCESS).
   * FINDER-FS: files are reached only through `daemon`, which also runs commands, so `daemon` requires
   * `ssh`: a principal without a shell never gets one through the files path.
   */
  "cloud.connectServices": CloudConnectServices,
  /**
   * Pause a running Cloud machine when its own activity reports show no sessions and no activity past
   * its idle policy. Default off until auto-start of paused machines is decided (with no auto-start, a
   * paused machine needs a manual Start on return).
   */
  "cloud.idlePause": Schema.Boolean,
  // RFD 0211 (sandboxing and lockdown), "The org admin": one policy, read by the platform at create and by the app
  // at launch (team.device.policy). Each list is an allowlist and an absent key adds no limit; a chat's own ask or a
  // member's setting can only tighten what the team sets here.
  /** Which clouds may run the team's chats: `cmux` (ours) or a bring-your-own-cloud account (`byoc:<account>`). */
  "cloud.providers": Schema.Array(ProviderId).check(Schema.isMinLength(1), Schema.isMaxLength(50)),
  /** Allowed regions, by the provider's region id (`us-west`). */
  "cloud.regions": Schema.Array(RegionId).check(Schema.isMinLength(1), Schema.isMaxLength(50)),
  /**
   * The team's egress for Cloud machines, met with the deployment's and the chat's own (each level only tightens):
   * `full` adds no limit, `allowlist` names presets and exact DNS names, `none` gives the machine no internet.
   */
  "cloud.egress": TeamEgress,
  /** Agent harnesses (`claude`, `codex`, ...) the team's chats may run, here and on the team's Macs. */
  "agents.harnesses": Schema.Array(AgentHarnessId).check(Schema.isMinLength(1), Schema.isMaxLength(50)),
  /** Model ids (`claude-opus-5-5`; a trailing `*` matches a family) the team's chats may use. */
  "agents.models": Schema.Array(ModelPattern).check(Schema.isMinLength(1), Schema.isMaxLength(100)),
  /** Globs of Mac folders that may be projected to a Cloud machine (`~/work/**`); absent: any folder. */
  "projection.folders": Schema.Array(FolderGlob).check(Schema.isMinLength(1), Schema.isMaxLength(100)),
  /** Projections mount the picked folder without an upper layer: the machine cannot change it. */
  "projection.readOnly": Schema.Boolean,
  /** Bring Back and `cmux link project back` / `sync pull` may copy a machine's changes to the Mac. */
  "projection.syncBack": Schema.Boolean,
  /** Seatbelt for local agents (`sessions.sandbox`): `on` (the user may turn it off) or `required`. */
  "sandbox.local": Schema.Literals(["on", "required"]),
  "telemetry.level": Schema.Literals(["full", "crash_only", "off"]),
  "updates.channel": Schema.Literals(["stable", "nightly"]),
  "updates.minimumVersion": Version,
  "retention.cuaEventsDays": intBetween(1, RETENTION_MAX.cuaEventsDays),
  "retention.cuaFramesDays": intBetween(1, RETENTION_MAX.cuaFramesDays),
  "retention.transcriptDays": intBetween(1, 3650),
  "retention.auditDays": intBetween(AUDIT_RETENTION_MIN_DAYS, 3650),
  "sso.enforce": Schema.Boolean,
  "sso.enforceForOwners": Schema.Boolean,
  "sso.allowGuests": Schema.Boolean,
  "sso.sessionMaxAgeHours": intBetween(1, 24 * 90),
  "sso.idleTimeoutHours": intBetween(1, 24 * 90),
  "agents.allowedClasses": Schema.Array(Schema.Literals(["mux", "agent", "run"])),
  /**
   * cmux.json settings for managed devices, by key path, each enforced or a
   * default. The app keeps only keys its settings catalog lists. The outer
   * PolicyValue mode is ignored (each entry has its own).
   */
  "device.settings": Schema.Record(SettingPath, DeviceSetting).check(Schema.isMaxProperties(200))
} as const

export type PolicyKey = keyof typeof policyKeySchemas
export const policyKeys = Object.keys(policyKeySchemas) as ReadonlyArray<PolicyKey>

/** Product defaults (what an absent key means). Documented in spec/enterprise.md 4.2. */
export const policyProductDefaults: { readonly [K in PolicyKey]?: (typeof policyKeySchemas)[K]["Type"] } = {
  "github.repoScope": "linking_user_repos",
  "github.requireOrgAdmin": false,
  "github.repoAllowList": [],
  "github.allowWorkflows": false,
  "github.allowPersonalLoginProxy": true,
  "integrations.allowedProviders": "all",
  "mcp.server": "user_choice",
  "mcp.remoteTransport": false,
  "apps.install": "any",
  "apps.allowedTiers": ["first-party", "verified", "community", "unverified"],
  "apps.allowList": [],
  "apps.forcedInstalls": [],
  "computerUse.allowed": true,
  "browserAutomation.rawCdp": true,
  "cloud.sandboxes": true,
  "cloud.connectServices": ["daemon", "ssh"],
  "cloud.idlePause": false,
  "cloud.egress": { mode: "full" },
  "projection.readOnly": false,
  "projection.syncBack": true,
  "sandbox.local": "on",
  "telemetry.level": "full",
  "updates.channel": "stable",
  "retention.cuaEventsDays": RETENTION_MAX.cuaEventsDays,
  "retention.cuaFramesDays": RETENTION_MAX.cuaFramesDays,
  "retention.auditDays": 400,
  "sso.enforce": false,
  "sso.enforceForOwners": false,
  "sso.allowGuests": true,
  "agents.allowedClasses": ["mux", "agent", "run"]
}

/**
 * Keys sent to managed devices (team.device.policy) and applied there (spec/enterprise.md 4.4); the rest are enforced
 * by cloud owners only. `agents.*` are both: the platform refuses at create, the app at a local start.
 */
export const deviceScopedPolicyKeys: ReadonlySet<PolicyKey> = new Set<PolicyKey>([
  "agents.harnesses",
  "agents.models",
  "github.allowPersonalLoginProxy",
  "projection.folders",
  "projection.readOnly",
  "projection.syncBack",
  "sandbox.local",
  "mcp.server",
  "mcp.remoteTransport",
  "computerUse.allowed",
  "browserAutomation.rawCdp",
  "telemetry.level",
  "updates.channel"
])

export const PolicyKeyName = Schema.Literals(policyKeys as unknown as readonly [PolicyKey, ...Array<PolicyKey>]).annotate({
  identifier: "PolicyKey",
  description: "A team policy key (spec/enterprise.md 4.2)."
})

const fields = Object.fromEntries(policyKeys.map((k) => [k, Schema.optionalKey(policyValue(policyKeySchemas[k]))])) as {
  readonly [K in PolicyKey]: Schema.optionalKey<Schema.Struct<{ value: (typeof policyKeySchemas)[K]; mode: typeof PolicyMode }>>
}

export const TeamPolicyValues = Schema.Struct(fields).annotate({
  identifier: "TeamPolicyValues",
  description: "Set keys of a team policy; an absent key means the product default and the user's choice."
})

export const TeamPolicy = Schema.Struct({
  version: Int,
  values: TeamPolicyValues,
  updated_at: Schema.NullOr(Int),
  updated_by: Schema.NullOr(Schema.String)
}).annotate({ identifier: "TeamPolicy" })

export const TeamPolicyVersion = Schema.Struct({
  version: Int,
  values: TeamPolicyValues,
  changed: Schema.Array(PolicyKeyName),
  actor: Schema.NullOr(Schema.String),
  at: Int,
  reason: Schema.NullOr(Schema.String),
  rollback_of: Schema.NullOr(Int)
}).annotate({ identifier: "TeamPolicyVersion" })

export const PolicyChange = Schema.Struct({
  key: PolicyKeyName,
  /** The new value, or null to clear the key (product default, user's choice). */
  value: Schema.NullOr(Schema.Struct({ value: Schema.Unknown, mode: PolicyMode }))
}).annotate({ identifier: "PolicyChange" })

/** Decodes one key's PolicyValue with that key's schema. */
export const policyValueSchema = (key: PolicyKey) => policyValue(policyKeySchemas[key])
