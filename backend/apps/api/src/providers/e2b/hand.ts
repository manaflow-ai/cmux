import type { Env } from "../../env.ts"
import type { MadeMachine, SandboxProvider } from "../../hand-providers.ts"

/**
 * Hand sandboxes on E2B (hand-providers.ts): the hands-only key HAND_E2B_API_KEY, the template
 * HAND_E2B_TEMPLATE (default `base`). The control plane is E2B's REST API (POST /sandboxes, pause,
 * DELETE, GET /v2/sandboxes); a command runs through the sandbox's own daemon (envd), whose
 * process.Process/Start is a Connect server stream, read here to its end event for the exit code.
 */
const TIMEOUT_MS = 20_000
/** Seconds E2B keeps a sandbox before its timeout (then pauses it: autoPause). E2B's cap is per plan. */
const LIFETIME_SECONDS = 3600
const ENVD_PORT = 49983

const apiBase = (env: Env) => (env.HAND_E2B_API_URL || "https://api.e2b.dev").replace(/\/+$/, "")
/** The sandbox domain (`e2b.app`); a sandbox's daemon is https://49983-<id>.<domain>. */
const sandboxDomain = (env: Env) => env.HAND_E2B_DOMAIN || "e2b.app"
const e2b = (env: Env, method: string, path: string, body?: unknown, ms = TIMEOUT_MS) =>
  fetch(`${apiBase(env)}${path}`, {
    method,
    headers: { "x-api-key": env.HAND_E2B_API_KEY ?? "", "content-type": "application/json" },
    redirect: "manual",
    signal: AbortSignal.timeout(ms),
    ...(body === undefined ? {} : { body: JSON.stringify(body) })
  }).catch(() => null)

/** One Connect envelope: a flags byte, a big-endian length, then the JSON message. */
export const connectEnvelope = (message: unknown): Uint8Array => {
  const json = new TextEncoder().encode(JSON.stringify(message))
  const out = new Uint8Array(5 + json.length)
  new DataView(out.buffer).setUint32(1, json.length)
  out.set(json, 5)
  return out
}

/** The exit code of a Process/Start stream: its `end` event's exitCode (proto3 JSON leaves out a 0), or null with no end event. */
export const connectExitCode = (bytes: Uint8Array): number | null => {
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength)
  let at = 0
  while (at + 5 <= bytes.length) {
    const flags = bytes[at]!
    const len = view.getUint32(at + 1)
    if (at + 5 + len > bytes.length) return null
    const msg = JSON.parse(new TextDecoder().decode(bytes.subarray(at + 5, at + 5 + len)) || "{}") as {
      event?: { end?: { exitCode?: number; exited?: boolean } }
      error?: unknown
    }
    at += 5 + len
    if (flags & 0x02) return null // the end-of-stream trailer before any end event: an error
    const end = msg.event?.end
    if (end) return typeof end.exitCode === "number" ? end.exitCode : 0
  }
  return null
}

export const e2bHands: SandboxProvider = {
  id: "e2b",
  keyVar: "HAND_E2B_API_KEY",
  probe: async (env) => { const res = await e2b(env, "GET", "/v2/sandboxes?limit=1"); return { ok: Boolean(res?.ok), status: res ? res.status : null } },
  ready: (env) => Boolean(env.HAND_E2B_API_KEY),
  canManage: (env) => Boolean(env.HAND_E2B_API_KEY),
  async create(env, input) {
    const res = await e2b(env, "POST", "/sandboxes", {
      templateID: env.HAND_E2B_TEMPLATE || "base",
      timeout: LIFETIME_SECONDS,
      autoPause: true,
      secure: true,
      metadata: { cmux_name: input.name, cmux_hand: input.hand, cmux_owner: input.owner, cmux_deployment: input.deployment }
    })
    const body = (await res?.json().catch(() => null)) as { sandboxID?: string } | null
    return res?.ok && body?.sandboxID ? { id: body.sandboxID } : null
  },
  async exec(env, id, command, timeoutMs) {
    // The daemon's access token is the sandbox's own (secure: true); the detail read gives it.
    const detail = await e2b(env, "GET", `/sandboxes/${encodeURIComponent(id)}`)
    if (!detail?.ok) return null
    const token = ((await detail.json().catch(() => null)) as { envdAccessToken?: string } | null)?.envdAccessToken
    const res = await fetch(`https://${ENVD_PORT}-${encodeURIComponent(id)}.${sandboxDomain(env)}/process.Process/Start`, {
      method: "POST",
      headers: {
        "content-type": "application/connect+json",
        "connect-protocol-version": "1",
        authorization: `Basic ${btoa("root:")}`,
        ...(token ? { "x-access-token": token } : {})
      },
      body: connectEnvelope({ process: { cmd: "/bin/bash", args: ["-l", "-c", command], envs: {} } }),
      redirect: "manual",
      signal: AbortSignal.timeout(timeoutMs + 10_000)
    }).catch(() => null)
    if (!res?.ok) return null
    const bytes = await res.arrayBuffer().then((b) => new Uint8Array(b), () => null)
    return bytes ? connectExitCode(bytes) : null
  },
  async pause(env, id) {
    const res = await e2b(env, "POST", `/sandboxes/${encodeURIComponent(id)}/pause`)
    // 409: already paused.
    return res !== null && (res.ok || res.status === 409)
  },
  async remove(env, id) {
    const res = await e2b(env, "DELETE", `/sandboxes/${encodeURIComponent(id)}`)
    return res !== null && (res.ok || res.status === 404)
  },
  async list(env, prefix) {
    const out: Array<MadeMachine> = []
    let next: string | null = null
    for (let page = 0; page < 20; page++) {
      const q = new URLSearchParams({ state: "running,paused", limit: "100" })
      if (next) q.set("nextToken", next)
      const res = await e2b(env, "GET", `/v2/sandboxes?${q}`)
      if (!res?.ok) break
      const rows = ((await res.json().catch(() => [])) as Array<{ sandboxID?: string; startedAt?: string; metadata?: Record<string, unknown> | null }>) ?? []
      for (const s of Array.isArray(rows) ? rows : []) {
        const m = s.metadata ?? {}
        if (!s.sandboxID || typeof m.cmux_hand !== "string" || typeof m.cmux_name !== "string" || !m.cmux_name.startsWith(`${prefix}hand-`)) continue
        out.push({ id: s.sandboxID, created_at: Date.parse(s.startedAt ?? ""), hand: m.cmux_hand, deployment: typeof m.cmux_deployment === "string" ? m.cmux_deployment : undefined })
      }
      next = res.headers.get("x-next-token")
      if (!next) break
    }
    return out
  }
}
