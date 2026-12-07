import type { Env } from "../../env.ts"
import type { MadeMachine, SandboxProvider } from "../../hand-providers.ts"

/**
 * Hand sandboxes on Daytona (hand-providers.ts): the hands-only key HAND_DAYTONA_API_KEY, an optional
 * snapshot HAND_DAYTONA_SNAPSHOT (unset: Daytona's default), and HAND_DAYTONA_TARGET (region). REST:
 * POST /sandbox, GET /sandbox/{id}, POST /sandbox/{id}/stop, DELETE /sandbox/{id}, GET /sandbox?labels=,
 * and the toolbox's process/execute, which answers with the command's exit code.
 */
const TIMEOUT_MS = 20_000
/** Minutes idle before Daytona stops a hand sandbox (its own auto-stop). */
const AUTO_STOP_MINUTES = 30
const START_WAIT_MS = 90_000

const apiBase = (env: Env) => (env.HAND_DAYTONA_API_URL || "https://app.daytona.io/api").replace(/\/+$/, "")
const daytona = (env: Env, method: string, path: string, body?: unknown, ms = TIMEOUT_MS) =>
  fetch(`${apiBase(env)}${path}`, {
    method,
    headers: { authorization: `Bearer ${env.HAND_DAYTONA_API_KEY}`, "content-type": "application/json" },
    redirect: "manual",
    signal: AbortSignal.timeout(ms),
    ...(body === undefined ? {} : { body: JSON.stringify(body) })
  }).catch(() => null)

const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms))

/** Daytona makes a sandbox in the background: wait for `started` (true), a failed state or the bound (false). */
const waitStarted = async (env: Env, id: string, boundMs: number, stepMs: number): Promise<boolean> => {
  const until = Date.now() + boundMs
  for (;;) {
    const res = await daytona(env, "GET", `/sandbox/${encodeURIComponent(id)}`)
    const state = res?.ok ? ((await res.json().catch(() => null)) as { state?: string } | null)?.state : undefined
    if (state === "started") return true
    if (state === "error" || state === "build_failed" || state === "destroyed") return false
    if (Date.now() + stepMs > until) return false
    await sleep(stepMs)
  }
}

export const daytonaHands: SandboxProvider & { startStepMs: number } = {
  id: "daytona",
  keyVar: "HAND_DAYTONA_API_KEY",
  probe: async (env) => { const res = await daytona(env, "GET", "/sandbox"); return { ok: Boolean(res?.ok), status: res ? res.status : null } },
  startStepMs: 2000,
  ready: (env) => Boolean(env.HAND_DAYTONA_API_KEY),
  canManage: (env) => Boolean(env.HAND_DAYTONA_API_KEY),
  async create(env, input) {
    const res = await daytona(env, "POST", "/sandbox", {
      name: input.name,
      ...(env.HAND_DAYTONA_SNAPSHOT ? { snapshot: env.HAND_DAYTONA_SNAPSHOT } : {}),
      ...(env.HAND_DAYTONA_TARGET ? { target: env.HAND_DAYTONA_TARGET } : {}),
      user: "root",
      public: false,
      autoStopInterval: AUTO_STOP_MINUTES,
      labels: { cmux_name: input.name, cmux_hand: input.hand, cmux_owner: input.owner, cmux_deployment: input.deployment }
    })
    const body = (await res?.json().catch(() => null)) as { id?: string } | null
    return res?.ok && body?.id ? { id: body.id } : null
  },
  async exec(env, id, command, timeoutMs) {
    if (!(await waitStarted(env, id, START_WAIT_MS, daytonaHands.startStepMs))) return null
    const res = await daytona(
      env,
      "POST",
      `/toolbox/${encodeURIComponent(id)}/toolbox/process/execute`,
      { command: `bash -lc ${JSON.stringify(command)}`, timeout: Math.ceil(timeoutMs / 1000) },
      timeoutMs + 10_000
    )
    const ran = (await res?.json().catch(() => null)) as { exitCode?: number | null } | null
    return res?.ok && typeof ran?.exitCode === "number" ? ran.exitCode : null
  },
  async pause(env, id) {
    const res = await daytona(env, "POST", `/sandbox/${encodeURIComponent(id)}/stop`)
    return res !== null && res.ok
  },
  async remove(env, id) {
    const res = await daytona(env, "DELETE", `/sandbox/${encodeURIComponent(id)}`)
    return res !== null && (res.ok || res.status === 404)
  },
  async list(env, prefix) {
    // Every sandbox of this key; the hand label and this deployment's name prefix pick ours.
    const res = await daytona(env, "GET", "/sandbox")
    if (!res?.ok) return []
    const body = (await res.json().catch(() => [])) as unknown
    const rows = (Array.isArray(body) ? body : ((body as { items?: unknown[] })?.items ?? [])) as Array<{ id?: string; createdAt?: string; labels?: Record<string, unknown> | null }>
    const out: Array<MadeMachine> = []
    for (const s of rows) {
      const l = s.labels ?? {}
      if (!s.id || typeof l.cmux_hand !== "string" || typeof l.cmux_name !== "string" || !l.cmux_name.startsWith(`${prefix}hand-`)) continue
      out.push({ id: s.id, created_at: Date.parse(s.createdAt ?? ""), hand: l.cmux_hand, deployment: typeof l.cmux_deployment === "string" ? l.cmux_deployment : undefined })
    }
    return out
  }
}
