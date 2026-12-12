/**
 * Shared types and validators for cmux-next feature flags (PlanetScale Vitess + Cloudflare Worker).
 *
 * Naming follows scripts/lint-feature-flags.py: lowercase kebab-case with a type suffix
 * (-release, -experiment, -permission, -ops) and positive phrasing (no negation tokens).
 */

export const FLAG_KINDS = ["boolean", "multivariate", "json"] as const
export type FlagKind = (typeof FLAG_KINDS)[number]

export const FLAG_STATUSES = ["active", "archived", "retired"] as const
export type FlagStatus = (typeof FLAG_STATUSES)[number]

export const FLAG_ENVS = ["development", "staging", "production"] as const
export type FlagEnv = (typeof FLAG_ENVS)[number]

export const BUCKETING_UNITS = ["install_id", "user_id", "team_id", "device_id"] as const
export type BucketingUnit = (typeof BUCKETING_UNITS)[number]

export const SUBJECT_TYPES = ["user", "team", "install", "email", "cohort"] as const
export type SubjectType = (typeof SUBJECT_TYPES)[number]

export const ACTOR_KINDS = ["cli", "mcp", "api", "ui", "ci"] as const
export type ActorKind = (typeof ACTOR_KINDS)[number]

export const OPERATORS = [
  "eq",
  "neq",
  "in",
  "not_in",
  "contains",
  "starts_with",
  "ends_with",
  "regex",
  "semver_gte",
  "semver_gt",
  "semver_lte",
  "semver_lt",
  "gt",
  "gte",
  "lt",
  "lte",
  "exists",
  "in_segment"
] as const
export type Operator = (typeof OPERATORS)[number]

export type JsonValue = null | boolean | number | string | ReadonlyArray<JsonValue> | { readonly [k: string]: JsonValue }

export interface FlagPredicate {
  /** Context attribute: `user_id`, `team_id`, `install_id`, `device_id`, `email`, `email_domain`, `plan_id`, `channel`, `platform`, `app_version`, `os_version`, `country`, `cohort`, or `traits.<key>`. */
  readonly attr: string
  readonly op: Operator
  readonly value?: JsonValue
}

export interface VariantWeight {
  /** Weight in [0, 100]; total across weights must be <= 100. */
  readonly weight: number
  readonly value: JsonValue
  readonly variant: string
  readonly payload?: JsonValue
}

export interface RolloutServe {
  /** Percentage in [0, 100] (supports 0.01% precision). */
  readonly percentage: number
  readonly onValue: JsonValue
  readonly offValue?: JsonValue
  readonly onVariant?: string
  readonly offVariant?: string
  readonly payload?: JsonValue
  readonly salt?: string
}

export interface FlagServe {
  /** Direct value served to every matched context. */
  readonly value?: JsonValue
  readonly variant?: string
  readonly payload?: JsonValue
  /** Percentage rollout served deterministically by bucketing unit. */
  readonly rollout?: RolloutServe
  /** Weighted multivariate split across named variants. */
  readonly weights?: ReadonlyArray<VariantWeight>
  /** Optional custom bucketing salt overriding the config's salt. */
  readonly salt?: string
}

export interface FlagRule {
  readonly id: string
  readonly description?: string
  /** All clauses must match (AND). Empty clauses match everything. */
  readonly clauses: ReadonlyArray<FlagPredicate>
  readonly serve: FlagServe
}

export interface FlagPrerequisite {
  readonly flagKey: string
  readonly equals: JsonValue
}

export interface RampStep {
  /** ISO-8601 UTC timestamp when this percentage takes effect. */
  readonly at: string
  readonly percentage: number
}

export interface FlagSchedule {
  readonly startsAt?: string
  readonly endsAt?: string
  /** Progressive rollout steps sorted by `at`; overrides fallthrough rollout percentage once active. */
  readonly ramp?: ReadonlyArray<RampStep>
}

export interface FeatureFlagRecord {
  readonly key: string
  readonly kind: FlagKind
  readonly description: string
  readonly owner: string
  readonly reviewBy: string
  readonly status: FlagStatus
  readonly tags: ReadonlyArray<string>
  readonly defaultValue: JsonValue
  readonly createdAt: string
  readonly updatedAt: string
  readonly archivedAt: string | null
}

export interface FeatureFlagConfigRecord {
  readonly flagKey: string
  readonly env: FlagEnv
  readonly enabled: boolean
  readonly offValue: JsonValue
  readonly bucketingUnit: BucketingUnit
  readonly salt: string
  readonly rules: ReadonlyArray<FlagRule>
  readonly fallthrough: FlagServe
  readonly prerequisites: ReadonlyArray<FlagPrerequisite>
  readonly schedule: FlagSchedule | null
  readonly revision: number
  readonly updatedBy: string
  readonly updatedAt: string
}

export interface FeatureFlagOverrideRecord {
  readonly flagKey: string
  readonly env: FlagEnv
  readonly subjectType: SubjectType
  readonly subjectId: string
  readonly value: JsonValue
  readonly variant: string | null
  readonly payload: JsonValue | null
  readonly reason: string
  readonly expiresAt: string | null
  readonly updatedBy: string
  readonly updatedAt: string
}

export interface SegmentDefinition {
  readonly included?: ReadonlyArray<{ readonly subjectType: SubjectType; readonly subjectId: string }>
  readonly excluded?: ReadonlyArray<{ readonly subjectType: SubjectType; readonly subjectId: string }>
  /** OR of AND-clause groups. */
  readonly groups?: ReadonlyArray<ReadonlyArray<FlagPredicate>>
}

export interface FeatureFlagSegmentRecord {
  readonly key: string
  readonly description: string
  readonly rules: SegmentDefinition
  readonly updatedBy: string
  readonly updatedAt: string
}

export interface FeatureFlagRevisionRecord {
  readonly id: string
  readonly flagKey: string
  readonly env: FlagEnv
  readonly revision: number
  readonly snapshot: FeatureFlagConfigRecord
  readonly actor: string
  readonly actorKind: ActorKind
  readonly reason: string
  readonly createdAt: string
}

export interface CompiledSnapshot {
  readonly env: FlagEnv
  readonly etag: string
  readonly compiledAt: string
  readonly flags: Readonly<Record<string, FeatureFlagRecord>>
  readonly configs: Readonly<Record<string, FeatureFlagConfigRecord>>
  /** `${flagKey}` -> overrides for this env */
  readonly overrides: Readonly<Record<string, ReadonlyArray<FeatureFlagOverrideRecord>>>
  readonly segments: Readonly<Record<string, FeatureFlagSegmentRecord>>
}

export interface EvaluationContext {
  readonly distinctId?: string
  readonly installId?: string
  readonly deviceId?: string
  readonly userId?: string
  readonly teamId?: string
  readonly email?: string
  readonly emailDomain?: string
  readonly planId?: string
  readonly channel?: string
  readonly platform?: string
  readonly appVersion?: string
  readonly osVersion?: string
  readonly country?: string
  readonly cohort?: string
  readonly traits?: Readonly<Record<string, JsonValue>>
}

export type EvaluationReason =
  | "override"
  | "rule_match"
  | "fallthrough"
  | "disabled"
  | "prerequisite_failed"
  | "schedule_inactive"
  | "archived"
  | "not_found"

export interface FlagEvaluation {
  readonly key: string
  readonly value: JsonValue
  readonly variant?: string
  readonly payload?: JsonValue
  readonly reason: EvaluationReason
  readonly ruleId?: string
  readonly revision: number
  readonly bucket?: number
}

const FLAG_KEY_RE = /^[a-z0-9]+(-[a-z0-9]+)*-(release|experiment|permission)$/
const NEGATION_RE = /(^|-)(not|no|disable|disabled|hide|hidden)(-|$)/
const SEGMENT_KEY_RE = /^[a-z0-9]+(-[a-z0-9]+)*$/
const OWNER_RE = /^[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}$/
const DATE_RE = /^\d{4}-\d{2}-\d{2}$/
const ASCII_RE = /^[\x20-\x7e]+$/
const REDOS_BACKREF_RE = /\\[1-9]/

/** Rejects backreferences and any repeated group containing a quantifier or alternation (ReDoS guard). */
const hasUnsafeRegex = (pattern: string): boolean => {
  if (REDOS_BACKREF_RE.test(pattern)) return true
  const stack: Array<{ hasRepeatableOrAlt: boolean }> = []
  let inClass = false
  for (let i = 0; i < pattern.length; i++) {
    const ch = pattern[i]!
    if (ch === "\\") {
      i++
      continue
    }
    if (ch === "[" && !inClass) {
      inClass = true
      continue
    }
    if (ch === "]" && inClass) {
      inClass = false
      continue
    }
    if (inClass) continue
    if (ch === "(") {
      stack.push({ hasRepeatableOrAlt: false })
      continue
    }
    if (ch === ")") {
      const group = stack.pop()
      if (!group) continue
      const next = pattern[i + 1]
      const repeated = next === "+" || next === "*" || next === "{"
      if (repeated && group.hasRepeatableOrAlt) return true
      if (stack.length > 0 && (group.hasRepeatableOrAlt || repeated)) {
        stack[stack.length - 1]!.hasRepeatableOrAlt = true
      }
      continue
    }
    if ((ch === "+" || ch === "*" || ch === "?" || ch === "{" || ch === "|") && stack.length > 0) {
      stack[stack.length - 1]!.hasRepeatableOrAlt = true
    }
  }
  return false
}

export const isAsciiString = (v: unknown, max: number): v is string =>
  typeof v === "string" && v.trim().length > 0 && v.length <= max && ASCII_RE.test(v)

export const isValidFlagKey = (key: unknown): key is string =>
  typeof key === "string" && key.length <= 128 && FLAG_KEY_RE.test(key) && !NEGATION_RE.test(key)

export const isValidSegmentKey = (key: unknown): key is string =>
  typeof key === "string" && key.length <= 128 && SEGMENT_KEY_RE.test(key)

export const isValidOwner = (owner: unknown): owner is string =>
  typeof owner === "string" && OWNER_RE.test(owner)

export const isValidReviewDate = (date: unknown): date is string => {
  if (typeof date !== "string" || !DATE_RE.test(date)) return false
  const parsed = Date.parse(`${date}T00:00:00Z`)
  return !Number.isNaN(parsed) && new Date(parsed).toISOString().slice(0, 10) === date
}

export const isValidEnv = (env: unknown): env is FlagEnv =>
  typeof env === "string" && (FLAG_ENVS as ReadonlyArray<string>).includes(env)

export const isValidKind = (kind: unknown): kind is FlagKind =>
  typeof kind === "string" && (FLAG_KINDS as ReadonlyArray<string>).includes(kind)

export const isValidStatus = (status: unknown): status is FlagStatus =>
  typeof status === "string" && (FLAG_STATUSES as ReadonlyArray<string>).includes(status)

export const isValidBucketingUnit = (u: unknown): u is BucketingUnit =>
  typeof u === "string" && (BUCKETING_UNITS as ReadonlyArray<string>).includes(u)

export const isValidSubjectType = (s: unknown): s is SubjectType =>
  typeof s === "string" && (SUBJECT_TYPES as ReadonlyArray<string>).includes(s)

export const isValidActorKind = (k: unknown): k is ActorKind =>
  typeof k === "string" && (ACTOR_KINDS as ReadonlyArray<string>).includes(k)

export const isValidOperator = (op: unknown): op is Operator =>
  typeof op === "string" && (OPERATORS as ReadonlyArray<string>).includes(op)

export const envFromWorker = (raw: string | undefined): FlagEnv => {
  if (raw === "production") return "production"
  if (raw === "staging") return "staging"
  return "development"
}

export const validatePredicate = (p: unknown): string | null => {
  if (!p || typeof p !== "object" || Array.isArray(p)) return "predicate must be an object"
  const rec = p as Record<string, unknown>
  if (!isValidOperator(rec.op)) return `unknown operator: ${String(rec.op)}`
  if (rec.op === "in_segment") {
    if (!isValidSegmentKey(rec.value)) return "in_segment value must be a valid segment key"
    return null
  }
  if (typeof rec.attr !== "string" || rec.attr.length === 0 || rec.attr.length > 128) return "predicate.attr must be a non-empty string"
  if (rec.op === "regex") {
    if (typeof rec.value !== "string" || rec.value.length === 0 || rec.value.length > 128) return "regex value must be a non-empty string <= 128 chars"
    if (hasUnsafeRegex(rec.value)) return "regex pattern rejected (nested quantifiers, repeated alternations, or backreferences are not allowed)"
    try {
      new RegExp(rec.value)
    } catch {
      return "invalid regex syntax"
    }
  }
  return null
}

export const validateServe = (serve: unknown): string | null => {
  if (!serve || typeof serve !== "object" || Array.isArray(serve)) return "serve must be an object"
  const s = serve as Record<string, unknown>
  const modes = [s.value !== undefined, s.rollout !== undefined, s.weights !== undefined].filter(Boolean).length
  if (modes !== 1) return "serve must specify exactly one of value, rollout, or weights"
  if (s.rollout !== undefined) {
    const r = s.rollout as Record<string, unknown>
    if (!r || typeof r !== "object" || typeof r.percentage !== "number" || r.percentage < 0 || r.percentage > 100 || !Number.isFinite(r.percentage)) {
      return "rollout.percentage must be a finite number in [0, 100]"
    }
    if (r.onValue === undefined) return "rollout.onValue is required"
  }
  if (s.weights !== undefined) {
    if (!Array.isArray(s.weights) || s.weights.length === 0 || s.weights.length > 32) return "weights must be a non-empty array (<= 32)"
    let sum = 0
    for (const w of s.weights as Array<Record<string, unknown>>) {
      if (!w || typeof w !== "object" || typeof w.weight !== "number" || w.weight < 0 || w.weight > 100 || !Number.isFinite(w.weight)) {
        return "each weight must be in [0, 100]"
      }
      if (typeof w.variant !== "string" || !w.variant.trim()) return "each weight needs a non-empty variant"
      if (w.value === undefined) return "each weight needs a value"
      sum += w.weight
    }
    if (sum > 100.0001) return `sum of weights (${sum}) exceeds 100`
  }
  return null
}

export const validateSchedule = (schedule: unknown): string | null => {
  if (schedule === null || schedule === undefined) return null
  if (typeof schedule !== "object" || Array.isArray(schedule)) return "schedule must be an object or null"
  const sc = schedule as Record<string, unknown>
  if (sc.startsAt !== undefined && (typeof sc.startsAt !== "string" || Number.isNaN(Date.parse(sc.startsAt)))) return "schedule.startsAt must be ISO-8601"
  if (sc.endsAt !== undefined && (typeof sc.endsAt !== "string" || Number.isNaN(Date.parse(sc.endsAt)))) return "schedule.endsAt must be ISO-8601"
  if (sc.ramp !== undefined) {
    if (!Array.isArray(sc.ramp) || sc.ramp.length > 32) return "schedule.ramp must be an array (<= 32 steps)"
    for (const step of sc.ramp as Array<Record<string, unknown>>) {
      if (!step || typeof step !== "object" || typeof step.at !== "string" || Number.isNaN(Date.parse(step.at))) return "ramp step needs valid ISO-8601 `at`"
      if (typeof step.percentage !== "number" || step.percentage < 0 || step.percentage > 100) return "ramp step percentage must be in [0, 100]"
    }
  }
  return null
}
