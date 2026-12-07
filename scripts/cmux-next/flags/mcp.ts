#!/usr/bin/env bun
import { createInterface } from "node:readline"
import { FlagsClient, normalizeEnv, parseTtlToIso, type FlagEnv } from "./client.ts"

/**
 * Stdio MCP server for the cmux-next feature flags control plane.
 *
 * Implements Model Context Protocol JSON-RPC 2.0 (`initialize`, `tools/list`, `tools/call`) with
 * zero external dependencies. Every mutating tool requires an explicit `reason`, tags
 * `actorKind: "mcp"`, and respects `CMUX_FLAGS_MCP_READONLY_PROD=1` when set.
 */

export const MCP_TOOLS = [
  {
    name: "flags_list",
    description: "List cmux-next feature flags and their current environment configs (optionally filter stale or by tag/status).",
    inputSchema: {
      type: "object",
      properties: {
        env: { type: "string", enum: ["development", "staging", "production"], default: "production" },
        stale: { type: "boolean", description: "Only return active flags whose reviewBy date has passed." },
        tag: { type: "string" },
        status: { type: "string", enum: ["active", "archived", "retired"] }
      }
    }
  },
  {
    name: "flags_get",
    description: "Read full details for one feature flag: metadata, all environment configs, active overrides, and recent revision history.",
    inputSchema: {
      type: "object",
      required: ["key"],
      properties: {
        key: { type: "string" },
        env: { type: "string", enum: ["development", "staging", "production"], default: "production" }
      }
    }
  },
  {
    name: "flags_simulate",
    description: "Dry-run flag evaluation for a hypothetical context (installId, userId, teamId, channel, platform, appVersion, country, traits, now).",
    inputSchema: {
      type: "object",
      properties: {
        env: { type: "string", enum: ["development", "staging", "production"], default: "production" },
        keys: { type: "array", items: { type: "string" } },
        context: { type: "object" },
        now: { type: "string", description: "Optional ISO-8601 timestamp for testing schedules and progressive ramps." }
      }
    }
  },
  {
    name: "flags_history",
    description: "List immutable revision history for a flag in one environment.",
    inputSchema: {
      type: "object",
      required: ["key", "env"],
      properties: {
        key: { type: "string" },
        env: { type: "string", enum: ["development", "staging", "production"] },
        limit: { type: "number", default: 30 }
      }
    }
  },
  {
    name: "flags_create",
    description: "Create a new cmux-next feature flag (starts enabled at 0% rollout across dev/staging/prod). Requires positive kebab-case key ending in -release, -experiment, -permission, or -ops.",
    inputSchema: {
      type: "object",
      required: ["key", "kind", "description", "owner", "reviewBy", "defaultValue", "reason"],
      properties: {
        env: { type: "string", enum: ["development", "staging", "production"], default: "production" },
        key: { type: "string" },
        kind: { type: "string", enum: ["boolean", "multivariate", "json"] },
        description: { type: "string" },
        owner: { type: "string" },
        reviewBy: { type: "string", description: "YYYY-MM-DD" },
        defaultValue: {},
        tags: { type: "array", items: { type: "string" } },
        bucketingUnit: { type: "string", enum: ["install_id", "user_id", "team_id", "device_id"] },
        reason: { type: "string" }
      }
    }
  },
  {
    name: "flags_rollout",
    description: "Update a flag's rollout percentage (0..100) or enabled state in an environment with an audited reason.",
    inputSchema: {
      type: "object",
      required: ["key", "env", "reason"],
      properties: {
        key: { type: "string" },
        env: { type: "string", enum: ["development", "staging", "production"] },
        enabled: { type: "boolean" },
        percentage: { type: "number", minimum: 0, maximum: 100 },
        salt: { type: "string" },
        reason: { type: "string" }
      }
    }
  },
  {
    name: "flags_set_config",
    description: "Replace a flag's full targeting config (rules, fallthrough, prerequisites, schedule, bucketingUnit) for one environment.",
    inputSchema: {
      type: "object",
      required: ["key", "env", "enabled", "offValue", "fallthrough", "reason"],
      properties: {
        key: { type: "string" },
        env: { type: "string", enum: ["development", "staging", "production"] },
        enabled: { type: "boolean" },
        offValue: {},
        bucketingUnit: { type: "string", enum: ["install_id", "user_id", "team_id", "device_id"] },
        salt: { type: "string" },
        rules: { type: "array" },
        fallthrough: { type: "object" },
        prerequisites: { type: "array" },
        schedule: { type: ["object", "null"] },
        reason: { type: "string" }
      }
    }
  },
  {
    name: "flags_override",
    description: "Set a per-subject override (user, team, install, email, or cohort) with optional TTL (e.g. '7d', '24h').",
    inputSchema: {
      type: "object",
      required: ["key", "env", "subjectType", "subjectId", "value", "reason"],
      properties: {
        key: { type: "string" },
        env: { type: "string", enum: ["development", "staging", "production"] },
        subjectType: { type: "string", enum: ["user", "team", "install", "email", "cohort"] },
        subjectId: { type: "string" },
        value: {},
        variant: { type: "string" },
        payload: {},
        ttl: { type: "string", description: "Duration like 30m, 24h, 7d" },
        reason: { type: "string" }
      }
    }
  },
  {
    name: "flags_unoverride",
    description: "Remove a subject override.",
    inputSchema: {
      type: "object",
      required: ["key", "env", "subjectType", "subjectId"],
      properties: {
        key: { type: "string" },
        env: { type: "string", enum: ["development", "staging", "production"] },
        subjectType: { type: "string", enum: ["user", "team", "install", "email", "cohort"] },
        subjectId: { type: "string" }
      }
    }
  },
  {
    name: "flags_rollback",
    description: "Roll back a flag's environment config to a prior revision number.",
    inputSchema: {
      type: "object",
      required: ["key", "env", "revision", "reason"],
      properties: {
        key: { type: "string" },
        env: { type: "string", enum: ["development", "staging", "production"] },
        revision: { type: "number" },
        reason: { type: "string" }
      }
    }
  },
  {
    name: "flags_promote",
    description: "Promote a flag's config from one environment to another (e.g. staging -> production).",
    inputSchema: {
      type: "object",
      required: ["key", "fromEnv", "toEnv", "reason"],
      properties: {
        key: { type: "string" },
        fromEnv: { type: "string", enum: ["development", "staging", "production"] },
        toEnv: { type: "string", enum: ["development", "staging", "production"] },
        reason: { type: "string" }
      }
    }
  },
  {
    name: "flags_segment_list",
    description: "List reusable targeting segments.",
    inputSchema: {
      type: "object",
      properties: { env: { type: "string", enum: ["development", "staging", "production"], default: "production" } }
    }
  },
  {
    name: "flags_segment_set",
    description: "Create or update a reusable targeting segment.",
    inputSchema: {
      type: "object",
      required: ["key", "description", "rules"],
      properties: {
        env: { type: "string", enum: ["development", "staging", "production"], default: "production" },
        key: { type: "string" },
        description: { type: "string" },
        rules: { type: "object" }
      }
    }
  }
] as const

const assertWritable = (env: FlagEnv) => {
  if (env === "production" && process.env.CMUX_FLAGS_MCP_READONLY_PROD === "1") {
    throw new Error("MCP writes to production are disabled (CMUX_FLAGS_MCP_READONLY_PROD=1)")
  }
}

const reqStr = (args: Record<string, unknown>, field: string): string => {
  const v = args[field]
  if (typeof v !== "string" || !v.trim()) throw new Error(`'${field}' (non-empty string) is required`)
  return v.trim()
}

export const callMcpTool = async (
  name: string,
  args: Record<string, unknown>,
  deps: { fetcher?: typeof fetch; origin?: string; token?: string } = {}
): Promise<unknown> => {
  const env = normalizeEnv(String(args.env ?? args.toEnv ?? "production"))
  const client = new FlagsClient({ env, origin: deps.origin, token: deps.token, actorKind: "mcp", fetcher: deps.fetcher })
  switch (name) {
    case "flags_list":
      return client.listFlags({
        env,
        stale: Boolean(args.stale),
        tag: typeof args.tag === "string" ? args.tag : undefined,
        status: typeof args.status === "string" ? args.status : undefined
      })
    case "flags_get":
      return client.getFlag(reqStr(args, "key"))
    case "flags_simulate":
      return client.simulate(
        env,
        (args.context && typeof args.context === "object" ? args.context : {}) as Record<string, unknown>,
        Array.isArray(args.keys) ? args.keys.map(String) : undefined,
        typeof args.now === "string" ? args.now : undefined
      )
    case "flags_history":
      return client.history(reqStr(args, "key"), env, typeof args.limit === "number" ? args.limit : 30)
    case "flags_create":
      assertWritable(env)
      return client.createFlag(args)
    case "flags_rollout":
      assertWritable(env)
      return client.rollout(reqStr(args, "key"), env, {
        enabled: typeof args.enabled === "boolean" ? args.enabled : undefined,
        percentage: typeof args.percentage === "number" ? args.percentage : undefined,
        salt: typeof args.salt === "string" ? args.salt : undefined,
        reason: reqStr(args, "reason")
      })
    case "flags_set_config": {
      assertWritable(env)
      const key = reqStr(args, "key")
      const { key: _k, env: _e, ...rest } = args
      return client.setConfig(key, env, rest)
    }
    case "flags_override": {
      assertWritable(env)
      const expiresAt = typeof args.ttl === "string" ? parseTtlToIso(args.ttl) : null
      return client.setOverride(reqStr(args, "key"), env, {
        subjectType: reqStr(args, "subjectType"),
        subjectId: reqStr(args, "subjectId"),
        value: args.value,
        variant: args.variant ?? null,
        payload: args.payload ?? null,
        reason: reqStr(args, "reason"),
        expiresAt
      })
    }
    case "flags_unoverride":
      assertWritable(env)
      return client.deleteOverride(reqStr(args, "key"), env, reqStr(args, "subjectType"), reqStr(args, "subjectId"))
    case "flags_rollback":
      assertWritable(env)
      return client.rollback(reqStr(args, "key"), env, Number(args.revision), reqStr(args, "reason"))
    case "flags_promote": {
      const key = reqStr(args, "key")
      const fromEnv = normalizeEnv(reqStr(args, "fromEnv"))
      const toEnv = normalizeEnv(reqStr(args, "toEnv"))
      if (fromEnv === toEnv) throw new Error(`fromEnv and toEnv must be different environments (both resolved to '${fromEnv}')`)
      const reason = reqStr(args, "reason")
      const clampReason = (suffix: string) => `${reason.slice(0, Math.max(1, 512 - suffix.length))}${suffix}`
      assertWritable(toEnv)
      const srcClient = new FlagsClient({ env: fromEnv, origin: deps.origin, token: deps.token, actorKind: "mcp", fetcher: deps.fetcher })
      const dstClient = new FlagsClient({ env: toEnv, origin: deps.origin, token: deps.token, actorKind: "mcp", fetcher: deps.fetcher })
      const detail = (await srcClient.getFlag(key)) as { flag: Record<string, unknown>; configs: Record<string, Record<string, unknown>> }
      const srcCfg = detail.configs?.[fromEnv]
      if (!srcCfg) throw new Error(`flag '${key}' has no config in ${fromEnv}`)
      try {
        await dstClient.createFlag({
          key,
          kind: detail.flag.kind,
          description: detail.flag.description,
          owner: detail.flag.owner,
          reviewBy: detail.flag.reviewBy,
          tags: detail.flag.tags,
          defaultValue: detail.flag.defaultValue,
          reason: clampReason(` (ensure flag exists for promote from ${fromEnv})`)
        })
      } catch (e) {
        if (!String(e).includes("409")) throw e
      }
      return dstClient.setConfig(key, toEnv, {
        enabled: srcCfg.enabled,
        offValue: srcCfg.offValue,
        bucketingUnit: srcCfg.bucketingUnit,
        salt: srcCfg.salt,
        rules: srcCfg.rules,
        fallthrough: srcCfg.fallthrough,
        prerequisites: srcCfg.prerequisites,
        schedule: srcCfg.schedule,
        reason: clampReason(` (promoted from ${fromEnv} rev ${srcCfg.revision})`)
      })
    }
    case "flags_segment_list":
      return client.listSegments()
    case "flags_segment_set":
      assertWritable(env)
      return client.setSegment(reqStr(args, "key"), reqStr(args, "description"), (args.rules ?? {}) as Record<string, unknown>)
    default:
      throw new Error(`unknown tool '${name}'`)
  }
}

export const handleJsonRpc = async (
  msg: Record<string, unknown>,
  deps: { fetcher?: typeof fetch; origin?: string; token?: string } = {}
): Promise<Record<string, unknown> | null> => {
  const hasId = Object.hasOwn(msg, "id") && msg.id !== undefined
  const id = msg.id
  const method = msg.method
  if (!hasId) return null
  if (method === "ping") return { jsonrpc: "2.0", id, result: {} }
  if (method === "initialize") {
    return {
      jsonrpc: "2.0",
      id,
      result: {
        protocolVersion: "2024-11-05",
        capabilities: { tools: {} },
        serverInfo: { name: "cmux-flags", version: "1.0.0" }
      }
    }
  }
  if (method === "tools/list") {
    return { jsonrpc: "2.0", id, result: { tools: MCP_TOOLS } }
  }
  if (method === "tools/call") {
    const params = (msg.params ?? {}) as { name?: string; arguments?: Record<string, unknown> }
    try {
      const data = await callMcpTool(String(params.name ?? ""), params.arguments ?? {}, deps)
      return {
        jsonrpc: "2.0",
        id,
        result: { content: [{ type: "text", text: JSON.stringify(data, null, 2) }] }
      }
    } catch (e) {
      return {
        jsonrpc: "2.0",
        id,
        result: {
          isError: true,
          content: [{ type: "text", text: e instanceof Error ? e.message : String(e) }]
        }
      }
    }
  }
  return { jsonrpc: "2.0", id, error: { code: -32601, message: `method not found: ${String(method)}` } }
}

if (import.meta.main) {
  const rl = createInterface({ input: process.stdin, crlfDelay: Infinity })
  rl.on("line", async (line) => {
    const trimmed = line.trim()
    if (!trimmed) return
    let parsed: unknown
    try {
      parsed = JSON.parse(trimmed) as unknown
    } catch {
      process.stdout.write(`${JSON.stringify({ jsonrpc: "2.0", id: null, error: { code: -32700, message: "parse error" } })}\n`)
      return
    }
    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
      process.stdout.write(`${JSON.stringify({ jsonrpc: "2.0", id: null, error: { code: -32600, message: "invalid request" } })}\n`)
      return
    }
    const msg = parsed as Record<string, unknown>
    try {
      const reply = await handleJsonRpc(msg)
      if (reply) process.stdout.write(`${JSON.stringify(reply)}\n`)
    } catch (err) {
      const id = Object.hasOwn(msg, "id") && msg.id !== undefined ? msg.id : null
      process.stdout.write(`${JSON.stringify({ jsonrpc: "2.0", id, error: { code: -32603, message: err instanceof Error ? err.message : "internal error" } })}\n`)
    }
  })
}
