import { existsSync, readFileSync } from "node:fs"
import { homedir, userInfo } from "node:os"
import { join } from "node:path"

/**
 * Shared HTTP client for the cmux-next feature flags control plane (`/internal/v1/flags/*`).
 * Used by both `cli.ts` (`scripts/cmux-flags`) and `mcp.ts` (stdio MCP server).
 */

export type FlagEnv = "development" | "staging" | "production"

export const ORIGINS: Readonly<Record<FlagEnv, string>> = {
  development: "https://cmux-api-development.debussy.workers.dev",
  staging: "https://cloud-api-staging.cmux.dev",
  production: "https://cloud-api.cmux.dev"
}

export const normalizeEnv = (raw: string | undefined): FlagEnv => {
  const v = (raw ?? "development").trim().toLowerCase()
  if (v === "prod" || v === "production") return "production"
  if (v === "stg" || v === "staging") return "staging"
  if (v === "dev" || v === "development") return "development"
  throw new Error(`unknown env '${raw}'; expected development, staging, or production`)
}

const readSecretFile = (filePath: string): Record<string, string> => {
  if (!existsSync(filePath)) return {}
  const out: Record<string, string> = {}
  for (const line of readFileSync(filePath, "utf8").split("\n")) {
    let trimmed = line.trim()
    if (!trimmed || trimmed.startsWith("#")) continue
    if (trimmed.startsWith("export ")) trimmed = trimmed.slice(7).trim()
    const eq = trimmed.indexOf("=")
    if (eq <= 0) continue
    const k = trimmed.slice(0, eq).trim()
    let v = trimmed.slice(eq + 1).trim()
    if ((v.startsWith('"') && v.endsWith('"')) || (v.startsWith("'") && v.endsWith("'"))) v = v.slice(1, -1)
    out[k] = v
  }
  return out
}

export const resolveOrigin = (env: FlagEnv, explicitOrigin?: string): string =>
  (explicitOrigin?.trim() || process.env.CMUX_FLAGS_ORIGIN?.trim() || ORIGINS[env]).replace(/\/$/, "")

export const resolveToken = (env: FlagEnv, explicitToken?: string): string => {
  if (explicitToken?.trim()) return explicitToken.trim()
  const envKey = `FEATURE_FLAGS_ADMIN_TOKEN_${env.toUpperCase()}`
  if (process.env[envKey]?.trim()) return process.env[envKey]!.trim()
  if (process.env.FEATURE_FLAGS_ADMIN_TOKEN?.trim()) return process.env.FEATURE_FLAGS_ADMIN_TOKEN.trim()
  const apiSecrets = readSecretFile(join(homedir(), ".secrets", `cmux-next-api-${env}.env`))
  const flagSecrets = readSecretFile(join(homedir(), ".secrets", "cmux-next-flags.env"))
  const found =
    flagSecrets[envKey] ??
    apiSecrets[envKey] ??
    apiSecrets.FEATURE_FLAGS_ADMIN_TOKEN ??
    flagSecrets.FEATURE_FLAGS_ADMIN_TOKEN
  if (!found) {
    throw new Error(`missing FEATURE_FLAGS_ADMIN_TOKEN for ${env} (set env var or ~/.secrets/cmux-next-flags.env)`)
  }
  return found
}

export const defaultActor = (): string => {
  if (process.env.CMUX_FLAGS_ACTOR?.trim()) return process.env.CMUX_FLAGS_ACTOR.trim()
  try {
    return userInfo().username || "operator"
  } catch {
    return process.env.USER || "operator"
  }
}

export const parseTtlToIso = (ttl: string, nowMs = Date.now()): string => {
  const m = /^(\d+)([smhd])$/.exec(ttl.trim().toLowerCase())
  if (!m) throw new Error(`invalid ttl '${ttl}' (use e.g. 30m, 24h, 7d)`)
  const n = Number(m[1])
  const mult = m[2] === "s" ? 1_000 : m[2] === "m" ? 60_000 : m[2] === "h" ? 3_600_000 : 86_400_000
  return new Date(nowMs + n * mult).toISOString()
}

export interface FlagsClientOptions {
  readonly env: FlagEnv
  readonly origin?: string
  readonly token?: string
  readonly actor?: string
  readonly actorKind: "cli" | "mcp"
  readonly fetcher?: typeof fetch
}

export class FlagsClient {
  readonly env: FlagEnv
  readonly origin: string
  private readonly token: string
  readonly actor: string
  readonly actorKind: "cli" | "mcp"
  private readonly fetcher: typeof fetch

  constructor(opts: FlagsClientOptions) {
    this.env = opts.env
    this.origin = resolveOrigin(opts.env, opts.origin)
    this.token = resolveToken(opts.env, opts.token)
    this.actor = opts.actor ?? defaultActor()
    this.actorKind = opts.actorKind
    this.fetcher = opts.fetcher ?? fetch
  }

  async request<T = unknown>(method: string, path: string, body?: unknown): Promise<T> {
    const res = await this.fetcher(`${this.origin}${path}`, {
      method,
      headers: {
        authorization: `Bearer ${this.token}`,
        "x-cmux-actor": this.actor,
        "x-cmux-actor-kind": this.actorKind,
        ...(body !== undefined ? { "content-type": "application/json" } : {})
      },
      ...(body !== undefined ? { body: JSON.stringify(body) } : {})
    })
    const text = await res.text()
    const parsed = text ? (() => { try { return JSON.parse(text) } catch { return { raw: text } } })() : {}
    if (!res.ok) {
      const msg = (parsed as any)?.error?.message ?? (parsed as any)?.error ?? text
      throw new Error(`${method} ${path} -> ${res.status}: ${msg}`)
    }
    return parsed as T
  }

  listFlags(opts: { env?: FlagEnv; stale?: boolean; tag?: string; status?: string } = {}) {
    const q = new URLSearchParams({ env: opts.env ?? this.env })
    if (opts.stale) q.set("stale", "1")
    if (opts.tag) q.set("tag", opts.tag)
    if (opts.status) q.set("status", opts.status)
    return this.request("GET", `/internal/v1/flags?${q.toString()}`)
  }

  getFlag(key: string) {
    return this.request("GET", `/internal/v1/flags/${encodeURIComponent(key)}`)
  }

  createFlag(input: Record<string, unknown>) {
    return this.request("POST", "/internal/v1/flags", { ...input, actor: this.actor, actorKind: this.actorKind })
  }

  updateFlag(key: string, patch: Record<string, unknown>) {
    return this.request("PATCH", `/internal/v1/flags/${encodeURIComponent(key)}`, patch)
  }

  setConfig(key: string, env: FlagEnv, config: Record<string, unknown>) {
    return this.request("PUT", `/internal/v1/flags/${encodeURIComponent(key)}/config/${env}`, {
      ...config,
      actor: this.actor,
      actorKind: this.actorKind
    })
  }

  rollout(key: string, env: FlagEnv, input: { enabled?: boolean; percentage?: number; salt?: string; reason: string }) {
    return this.request("POST", `/internal/v1/flags/${encodeURIComponent(key)}/rollout/${env}`, {
      ...input,
      actor: this.actor,
      actorKind: this.actorKind
    })
  }

  setOverride(key: string, env: FlagEnv, input: Record<string, unknown>) {
    return this.request("PUT", `/internal/v1/flags/${encodeURIComponent(key)}/overrides/${env}`, {
      ...input,
      actor: this.actor
    })
  }

  deleteOverride(key: string, env: FlagEnv, subjectType: string, subjectId: string) {
    return this.request("DELETE", `/internal/v1/flags/${encodeURIComponent(key)}/overrides/${env}/${subjectType}/${encodeURIComponent(subjectId)}`)
  }

  history(key: string, env: FlagEnv, limit = 30) {
    return this.request("GET", `/internal/v1/flags/${encodeURIComponent(key)}/history/${env}?limit=${limit}`)
  }

  rollback(key: string, env: FlagEnv, revision: number, reason: string) {
    return this.request("POST", `/internal/v1/flags/${encodeURIComponent(key)}/rollback/${env}`, {
      actor: this.actor,
      actorKind: this.actorKind,
      revision,
      reason
    })
  }

  promote(key: string, fromEnv: FlagEnv, toEnv: FlagEnv, reason: string) {
    return this.request("POST", "/internal/v1/flags/promote", {
      actor: this.actor,
      actorKind: this.actorKind,
      key,
      fromEnv,
      toEnv,
      reason
    })
  }

  simulate(env: FlagEnv, context: Record<string, unknown>, keys?: ReadonlyArray<string>, now?: string) {
    return this.request("POST", "/internal/v1/flags/simulate", {
      env,
      context,
      ...(keys?.length ? { keys } : {}),
      ...(now ? { now } : {})
    })
  }

  listSegments() {
    return this.request("GET", "/internal/v1/flags/segments")
  }

  setSegment(key: string, description: string, rules: Record<string, unknown>) {
    return this.request("PUT", `/internal/v1/flags/segments/${encodeURIComponent(key)}`, {
      actor: this.actor,
      description,
      rules
    })
  }

  deleteSegment(key: string) {
    return this.request("DELETE", `/internal/v1/flags/segments/${encodeURIComponent(key)}`)
  }
}
