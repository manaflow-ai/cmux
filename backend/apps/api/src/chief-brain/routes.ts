import type { Env } from "../env.ts"
import { planRequiredDetails } from "@cmux/protocol"
import { callerOf, type Fail } from "../home-attachments.ts"
import { chiefOwnedBy } from "./brain-io.ts"
import { brainName, type ConfigPatch } from "./brain-do.ts"
import { childObject } from "./brain-spawn.ts"
import { githubOf } from "../chief-brain-cc/github.ts"
import { sandboxesOf } from "../chief-brain-cc/sandbox.ts"
import { ccConfigured } from "../chief-brain-cc/vm.ts"
import { chiefMainConversation } from "../domains/user-chief.ts"
import { PEER_NAME, PEER_TEXT_MAX } from "./brain-turn.ts"
import type { MemoryExport } from "../chief-durable/durable-do.ts"
import { type AppendBody, type AppendResult, type ImportBody, type ImportFail, type ImportStatus, MAX_IMPORT_BODY, type UndoBody, type UndoResult, parseAppendBody, parseImportBody } from "./memory-import.ts"
import { declared } from "../do-stub.ts"

/**
 * HTTP routes of the Chief brain (outside the op catalog, like the keyed acpmux start):
 *
 *   GET  /v1/chiefs/<agent>/brain           the owner: settings and state
 *   PUT  /v1/chiefs/<agent>/brain           the owner: {enabled?, model?, effort?, compactor_model?, role?, personality?, instructions?, chiefs?, teleport?}
 *        teleport: {to, id, at} | null, a move request the person's Mac acts on (brain-teleport.ts); GET returns it as config.teleport
 *        model: fake | claude-opus-5-5 | claude-sonnet-5-5 | claude-haiku-5-5 | openrouter:<vendor>/<model> | @cf/<vendor>/<model>
 *        effort: off | minimal | low | medium | high | xhigh | max (default low); model-gateway/routes.ts says who may use which
 *   POST /v1/chiefs/<agent>/peer            the owner: {from, text, key}: a message from one of the owner's Chiefs on
 *        another machine (the agent hub's forward, brain-turn.ts peerNote), queued in the chief's main conversation
 *   GET  /v1/chiefs/<agent>/github          the owner: the Chief's GitHub login (who, kind, scopes, expiry; never the token)
 *   POST /v1/chiefs/<agent>/github          the owner: {action: login | pat | mac | app | logout | status, ...} (chief-brain-cc/github.ts)
 *   GET  /v1/chiefs/<agent>/memory?conversation=<id>   the owner: the memory copy's state {count, nodes, state}
 *   GET  /v1/chiefs/<agent>/memory?conversation=<id>&export=1&after=<i>&limit=<n>   the owner: one page of the memory's
 *        messages after index `after` (-1: the first page, which also carries the summary nodes), for a move out of the cloud
 *   PUT  /v1/chiefs/<agent>/memory?conversation=<id>   the owner: one batch of a Mac Chief's memory copy (memory-import.ts)
 *   GET  /v1/chiefs/<agent>/runs?conversation=<id>&before=<ms>&limit=<n>   a member: the chief's runs there, newest first
 *   GET  /v1/chiefs/<agent>/runs/<run>?conversation=<id>&after_seq=<n>   a member: {run, steps, has_more}
 *        (a subagent's run `sub_<n>` is read from its own object, brain-spawn.ts)
 *   GET  /v1/chiefs/<agent>/machine-login/<run>?conversation=<id>   the owner's human session: pending provider sign-in status
 *   GET  /v1/chiefs/<agent>/computer        the owner: {used, entitled, acting?, computer: {id, state, name} | null, screen: {width, height},
 *        control: {holder: chief | human, since_ms, by?: chief | human, reason?, expires_ms?}}, the Chief's computer (chief-brain-cc/sandbox-computer.ts) for its
 *        profile's Computer section; never wakes it. entitled: the owner's personal team has a Cloud plan
 *   POST /v1/chiefs/<agent>/computer/control the owner's session: {action: take_over | hand_back} -> {control}; 404 with no computer.
 *        {action: provision} -> {computer: {id, state}} for the one it has, else 202 {provisioning: true} while one is made in
 *        the background (sandbox.ts COMPUTER_SIZE; the status says provisioning, then the computer, or provision_error);
 *        403 cloud.plan.required without a Cloud plan; 409 computer.unavailable where the Claude Code route is not configured
 *        A person's hold (by, expires_ms) returns to the Chief by itself 10 min after their last take_over or input
 *   POST /v1/chiefs/<agent>/computer/input  the owner's session while they hold it: {op: click | move | drag | scroll | type | key |
 *        open (open_url), x?, y?, to_x?, to_y?, button?, count?, text?, keys?, direction?, amount? (clamped to 1..30), url?} -> {done, control};
 *        409 computer.not_human until take_over, 409 computer.asleep (never woken). Both refuse a non-session caller
 *        (an install grant, a Chief's own) with 403 computer.user_origin_required
 *   GET  /v1/chiefs/<agent>/computer/screen the owner: the computer's screen as image/jpeg while it runs; 409 while it
 *        sleeps (not woken for a look), 404 with no computer
 *   POST /v1/chiefs/<agent>/machine-login/<run>?conversation=<id>   the owner's human session: {action: start | finish | cancel, loginId?, code?}
 *   GET  /v1/chiefs/<agent>/slack-awake?days=<1..31>   the owner: RFD 0123's Slack awake time, {allowance_seconds,
 *        default_seconds, max_seconds, days, senders: [{slack_team, slack_user, sender_is_owner, day, seconds, turns}],
 *        names: {<slack_user>: <Slack name>}} ("who spent my hours", newest UTC day first; default 7 days; a sender
 *        with no recorded name is absent from names)
 *   PUT  /v1/chiefs/<agent>/slack-awake     the owner's human session: {allowance_seconds: 0..86400 | null}, each
 *        non-owner's daily awake allowance (null: the 2 h default; 0: non-owners never wake it) -> the GET's value
 *
 * Run and Step are the trajectory wire's JSON (brain-runs.ts); members also get each change live as
 * a `conversation-run-changed` frame on the conversation socket.
 *
 * "The owner" is the chief's owner_user (MuxDO head) with a session, or an install whose grant
 * covers mutate-own; a chief's own token never changes its brain.
 */
export const CHIEF_BRAIN_PATH = /^\/v1\/chiefs\/(agent_[0-9A-HJKMNP-TV-Z]{26})\/(brain|github|memory|peer|slack-awake|computer(?:\/(?:screen|control|input))?|(?:runs|machine-login)(?:\/((?:run|sub)_[0-9]{1,15}))?)$/

const NO_STORE = { "cache-control": "no-store" }
const fail = (f: Fail) => Response.json({ ok: false, error: { code: f.code, message: f.message, ...f.extra } }, { status: f.status, headers: NO_STORE })
const ok = (value: unknown) => Response.json({ ok: true, value }, { headers: NO_STORE })
const PATCH_KEYS = new Set(["enabled", "model", "effort", "compactor_model", "role", "personality", "instructions", "chiefs", "teleport"])

export const handleChiefBrain = async (request: Request, env: Env, agent: string, path: string, run: string | undefined): Promise<Response> => {
  // Provider login never resolves a brain object before checking the human owner and membership.
  if (path === "machine-login") return handleMachineLogin(request, env, agent, run)
  if (env.CHIEF_BRAIN_ENABLED !== "1") return fail({ status: 404, code: "not_found", message: "Chief brains are off on this deployment" })
  const brain = env.CHIEF_BRAIN_DO.get(env.CHIEF_BRAIN_DO.idFromName(agent))
  if (path === "memory") return handleMemoryImport(request, env, agent, brain)
  if (path === "peer") return handlePeer(request, env, agent)
  if (path === "github") return handleGithub(request, env, agent)
  if (path === "slack-awake") return handleSlackAwake(request, env, agent)
  if (path === "computer" || path === "computer/screen") return handleComputer(request, env, agent, path)
  if (path === "computer/control" || path === "computer/input") return handleComputerControl(request, env, agent, path)
  if (path === "brain") {
    if (request.method !== "GET" && request.method !== "PUT") return fail({ status: 405, code: "method_not_allowed", message: "GET or PUT" })
    const caller = await callerOf(request, env, "read")
    if ("status" in caller) return fail(caller)
    const p = caller.principal
    if (p.kind !== "session" && !(p.grant_classes ?? []).includes("mutate-own")) return fail({ status: 403, code: "auth.forbidden", message: "grant does not cover mutate-own" })
    const owned = await chiefOwnedBy(env, agent, p)
    if (!owned) return fail({ status: 403, code: "auth.forbidden", message: "only the chief's owner changes its brain" })
    if (request.method === "GET") return ok(await brain.status())
    const body = (await request.json().catch(() => null)) as Record<string, unknown> | null
    if (!body || typeof body !== "object" || Array.isArray(body) || Object.keys(body).some((k) => !PATCH_KEYS.has(k))) {
      return fail({ status: 400, code: "validation.invalid", message: `body is an object of ${[...PATCH_KEYS].join(", ")}` })
    }
    const r = await brain.configure(agent, owned.owner, body as ConfigPatch)
    return r.ok ? ok(r.config) : fail({ status: r.code === "auth.forbidden" ? 403 : r.code.startsWith("chief_") ? 409 : 400, code: r.code, message: r.message })
  }
  if (request.method !== "GET") return fail({ status: 405, code: "method_not_allowed", message: "GET" })
  const caller = await callerOf(request, env, "read")
  if ("status" in caller) return fail(caller)
  const url = new URL(request.url)
  const num = (k: string) => {
    const v = url.searchParams.has(k) ? Number(url.searchParams.get(k)) : Number.NaN
    return Number.isFinite(v) ? v : undefined
  }
  // One answer for a run (or conversation) that does not exist and one the caller may not see: no existence probe.
  const hidden = { status: 404, code: "not_found", message: "no such run" }
  const member = async (conversation: string) => {
    const conv = declared(env.CONVERSATION_DO.get(env.CONVERSATION_DO.idFromName(conversation)))
    return (await conv.readOp(conversation, caller.principal, "conversation.history", { limit: 1 })).ok
  }
  const conversation = url.searchParams.get("conversation") ?? ""
  if (!/^conv_(?:dm_)?[0-9A-HJKMNP-TV-Z]{26}$/.test(conversation)) return fail({ status: 400, code: "validation.invalid", message: "conversation is required" })
  // Membership first: a non-member never reaches (or creates) a brain object.
  if (!(await member(conversation))) return fail(hidden)
  const convBrain = env.CHIEF_BRAIN_DO.get(env.CHIEF_BRAIN_DO.idFromName(brainName(agent, conversation)))
  if (!run) return ok(await convBrain.runs(conversation, num("before"), Math.min(Math.max(Math.floor(num("limit") ?? 20), 1), 100)))
  // Step tool inputs are JSON values (unknown), which the RPC stub type cannot express: read the shape here.
  const sub = /^sub_([0-9]{1,15})$/.exec(run)
  if (sub && !(await (convBrain as unknown as { spawned(n: number): Promise<boolean> }).spawned(Number(sub[1])))) return fail(hidden)
  const archived = sub ? await (convBrain as unknown as { spawnRun(n: number, after: number): Promise<{ run: { conversation: string } } | null> }).spawnRun(Number(sub[1]), Math.max(0, Math.floor(num("after_seq") ?? 0))) : null
  if (archived) return archived.run.conversation === conversation ? ok(archived) : fail(hidden)
  const holder = sub ? env.CHIEF_BRAIN_DO.get(env.CHIEF_BRAIN_DO.idFromName(childObject(agent, conversation, Number(sub[1])))) : convBrain
  const found = (await (holder.run(run, Math.max(0, Math.floor(num("after_seq") ?? 0)), 500) as unknown as Promise<{ run: { conversation: string } } | null>))
  return found && found.run.conversation === conversation ? ok(found) : fail(hidden)
}

/** RFD 0123: the owner reads who spent the Chief's Slack hours and sets each non-owner's daily allowance. */
const handleSlackAwake = async (request: Request, env: Env, agent: string): Promise<Response> => {
  if (request.method !== "GET" && request.method !== "PUT") return fail({ status: 405, code: "method_not_allowed", message: "GET or PUT" })
  const caller = await callerOf(request, env, "read")
  if ("status" in caller) return fail(caller)
  const p = caller.principal
  // Reading takes the owner (a session, or a grant covering mutate-own); spending their hours takes their own session.
  if (request.method === "PUT" ? p.kind !== "session" : p.kind !== "session" && !(p.grant_classes ?? []).includes("mutate-own")) {
    return fail({ status: 403, code: "auth.forbidden", message: request.method === "PUT" ? "the owner's own session sets the allowance" : "grant does not cover mutate-own" })
  }
  const owned = await chiefOwnedBy(env, agent, p)
  if (!owned) return fail({ status: 403, code: "auth.forbidden", message: "only the chief's owner sees its Slack awake time" })
  // Slack turns run in the Chief's main conversation brain (platform-chief.ts), which keeps the meter.
  const brain = env.CHIEF_BRAIN_DO.get(env.CHIEF_BRAIN_DO.idFromName(brainName(agent, chiefMainConversation(agent))))
  const days = Number(new URL(request.url).searchParams.get("days") ?? 7)
  let set: number | null | undefined
  if (request.method === "PUT") {
    const body = (await request.json().catch(() => null)) as Record<string, unknown> | null
    if (!body || typeof body !== "object" || Array.isArray(body) || Object.keys(body).join() !== "allowance_seconds" || (body.allowance_seconds !== null && typeof body.allowance_seconds !== "number")) {
      return fail({ status: 400, code: "validation.invalid", message: "body is {allowance_seconds: 0..86400 | null}" })
    }
    set = body.allowance_seconds as number | null
  }
  const r = await brain.slackAwake({ ...(set !== undefined ? { set } : {}), days: Number.isFinite(days) ? days : 7 })
  if (!r.ok) return fail({ status: 400, code: r.code, message: "allowance_seconds is whole seconds in 0..86400, or null" })
  const { ok: _ok, ...value } = r
  return ok(value)
}

const LOGIN_HEADERS = { ...NO_STORE, "referrer-policy": "no-referrer" }
const loginFail = (f: Fail) => Response.json({ ok: false, error: { code: f.code, message: f.message, ...f.extra } }, { status: f.status, headers: LOGIN_HEADERS })
const LOGIN_HIDDEN: Fail = { status: 404, code: "not_found", message: "no such run" }
type MachineLoginBody = { action: "start" | "finish" | "cancel"; loginId?: string; code?: string }

const machineLoginBody = (raw: unknown): MachineLoginBody | null => {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return null
  const body = raw as Record<string, unknown>
  if (body.action === "start") return Object.keys(body).length === 1 ? { action: "start" } : null
  if (body.action !== "finish" && body.action !== "cancel") return null
  if (typeof body.loginId !== "string" || !body.loginId.trim() || /[\r\n\0]/.test(body.loginId)) return null
  const keys = body.action === "finish" ? ["action", "loginId", "code"] : ["action", "loginId"]
  if (Object.keys(body).some((key) => !keys.includes(key))) return null
  if (body.code !== undefined && (typeof body.code !== "string" || /[\r\n\0]/.test(body.code))) return null
  return { action: body.action, loginId: body.loginId, ...(typeof body.code === "string" ? { code: body.code } : {}) }
}

/** Provider/guest errors never cross the HTTP boundary (they can contain login credentials). */
const machineLoginFailure = (error: unknown): Fail => {
  const code = error instanceof Error ? error.message : ""
  if (code === "chief.machine.login_not_pending") return LOGIN_HIDDEN
  if (code === "chief.machine.login_changed") return { status: 409, code, message: "provider sign-in changed; read its status again" }
  if (code === "chief.machine.login_busy") return { status: 409, code, message: "provider sign-in is starting; read its status again" }
  if (code === "chief.machine.login_expired") return { status: 410, code, message: "provider sign-in expired; start again" }
  if (code === "chief.machine.invalid_login_code") return { status: 400, code: "validation.invalid", message: "provider sign-in code is invalid" }
  if (code === "hand.revoked" || code === "chief.machine.login_refused" || code === "chief.machine.binding_changed" || code === "chief.machine.permission_required") {
    return { status: 403, code: "auth.forbidden", message: "machine access is no longer allowed" }
  }
  return { status: 503, code: "chief.machine.login_unavailable", message: "provider sign-in is unavailable; try again", extra: { retryable: true } }
}

/** The owner's main conversation only; GET observes and POST alone may start/finish/cancel OAuth. */
const handleMachineLogin = async (request: Request, env: Env, agent: string, run: string | undefined): Promise<Response> => {
  if (env.CHIEF_BRAIN_ENABLED !== "1") return loginFail(LOGIN_HIDDEN)
  if (request.method !== "GET" && request.method !== "POST") return loginFail({ status: 405, code: "method_not_allowed", message: "GET or POST" })
  try {
    const caller = await callerOf(request, env, "read")
    if ("status" in caller) return loginFail(caller)
    const p = caller.principal
    if (p.kind !== "session" || p.agent !== undefined) return loginFail({ status: 403, code: "auth.forbidden", message: "provider sign-in requires the owner's human session" })
    if (!/^agent_[0-9A-HJKMNP-TV-Z]{26}$/.test(agent) || !run || !/^run_[0-9]{1,15}$/.test(run)) return loginFail(LOGIN_HIDDEN)
    const owned = await chiefOwnedBy(env, agent, p)
    if (!owned) return loginFail(LOGIN_HIDDEN)
    const conversation = new URL(request.url).searchParams.get("conversation") ?? ""
    if (conversation !== chiefMainConversation(agent)) return loginFail(LOGIN_HIDDEN)
    const conv = declared(env.CONVERSATION_DO.get(env.CONVERSATION_DO.idFromName(conversation)))
    if (!(await conv.readOp(conversation, p, "conversation.history", { limit: 1 })).ok) return loginFail(LOGIN_HIDDEN)
    const body = request.method === "POST" ? machineLoginBody(await request.json().catch(() => null)) : null
    if (request.method === "POST" && !body) return loginFail({ status: 400, code: "validation.invalid", message: "body is {action: start}, {action: finish, loginId, code?}, or {action: cancel, loginId}" })
    const brain = env.CHIEF_BRAIN_DO.get(env.CHIEF_BRAIN_DO.idFromName(brainName(agent, conversation)))
    const value = await brain.machineLogin(owned.owner, run, body?.action ?? "status", body ? { ...(body.loginId !== undefined ? { loginId: body.loginId } : {}), ...(body.code !== undefined ? { code: body.code } : {}) } : undefined)
    return Response.json({ ok: true, value }, { headers: LOGIN_HEADERS })
  } catch (error) {
    return loginFail(machineLoginFailure(error))
  }
}

type MemoryBrain = {
  status(): Promise<{ config: { enabled: boolean; brain_impl?: string } }>
  memoryImportStatus(): Promise<ImportStatus>
  memoryExport(after: number, limit: number): Promise<MemoryExport>
  memoryImport(body: ImportBody | AppendBody | UndoBody, brainOn: boolean): Promise<ImportStatus | ImportFail | (AppendResult & { ok: true }) | (UndoResult & { ok: true })>
}

/**
 * The memory copy of a Mac Chief into this Chief's brain of `conversation` (memory-import.ts): the
 * owner's session (or an install with mutate-own), a member of the conversation. The brain's own
 * on/off lives in the Chief's settings object (`brain`): a copy runs only while it is off.
 */
const handleMemoryImport = async (request: Request, env: Env, agent: string, settings: unknown): Promise<Response> => {
  if (request.method !== "GET" && request.method !== "PUT") return fail({ status: 405, code: "method_not_allowed", message: "GET or PUT" })
  const caller = await callerOf(request, env, "read")
  if ("status" in caller) return fail(caller)
  const p = caller.principal
  if (p.kind !== "session" && !(p.grant_classes ?? []).includes("mutate-own")) return fail({ status: 403, code: "auth.forbidden", message: "grant does not cover mutate-own" })
  if (!(await chiefOwnedBy(env, agent, p))) return fail({ status: 403, code: "auth.forbidden", message: "only the chief's owner copies its memory" })
  // Only the Chief's own main conversation (the owner and the Chief): a private memory never goes into a shared conversation's brain.
  const conversation = new URL(request.url).searchParams.get("conversation") ?? ""
  if (conversation !== chiefMainConversation(agent)) return fail({ status: 400, code: "validation.invalid", message: "conversation is the Chief's main conversation" })
  const conv = declared(env.CONVERSATION_DO.get(env.CONVERSATION_DO.idFromName(conversation)))
  if (!(await conv.readOp(conversation, p, "conversation.history", { limit: 1 })).ok) return fail({ status: 404, code: "not_found", message: "no such conversation" })
  const brain = declared(env.CHIEF_BRAIN_DO.get(env.CHIEF_BRAIN_DO.idFromName(brainName(agent, conversation))))
  if (request.method === "GET") {
    const params = new URL(request.url).searchParams
    if (params.get("export") !== "1") return ok(await brain.memoryImportStatus())
    // A move out of the cloud (chief-migration-DESIGN.md 4b): the owner reads its own memory back, page by page.
    const after = Number(params.get("after") ?? "-1")
    const limit = Number(params.get("limit") ?? "500")
    if (!Number.isInteger(after) || after < -1 || !Number.isInteger(limit) || limit < 1) return fail({ status: 400, code: "validation.invalid", message: "after is -1 or a message index, limit a positive integer" })
    return ok(await brain.memoryExport(after, Math.min(limit, 1000)))
  }
  const text = await capped(request, MAX_IMPORT_BODY)
  if (text === null) return fail({ status: 413, code: "validation.too_large", message: `one batch is at most ${MAX_IMPORT_BODY} bytes` })
  let raw: unknown = null
  try {
    raw = JSON.parse(text)
  } catch {}
  const appendBody = parseAppendBody(raw)
  const body = appendBody ?? parseImportBody(raw)
  if ("ok" in body) return fail(body)
  const config = (await (settings as MemoryBrain).status()).config
  if (config.brain_impl !== undefined && config.brain_impl !== "pi") return fail({ status: 409, code: "brain_impl", message: "this Chief's brain keeps its own memory elsewhere" })
  const on = config.enabled
  const r = await brain.memoryImport(body, on)
  if ("ok" in r && r.ok === false) return fail(r)
  return ok(r)
}

/** The body as text, or null when it is longer than `max` bytes (read with a cap: a large body is never held whole). */
const capped = async (request: Request, max: number): Promise<string | null> => {
  if (Number(request.headers.get("content-length") ?? 0) > max) return null
  if (!request.body) return ""
  const reader = request.body.getReader()
  const chunks: Array<Uint8Array> = []
  let size = 0
  for (;;) {
    const { done, value } = await reader.read()
    if (done) break
    size += value.byteLength
    if (size > max) return void (await reader.cancel().catch(() => undefined)), null
    chunks.push(value)
  }
  const all = new Uint8Array(size)
  let at = 0
  for (const c of chunks) all.set(c, (at += c.byteLength) - c.byteLength)
  return new TextDecoder().decode(all)
}

/** POST /v1/chiefs/<agent>/peer: the owner (a session, or an install whose grant covers mutate-own) forwards a peer Chief's message. */
const handlePeer = async (request: Request, env: Env, agent: string): Promise<Response> => {
  if (request.method !== "POST") return fail({ status: 405, code: "method_not_allowed", message: "POST" })
  const caller = await callerOf(request, env, "read")
  if ("status" in caller) return fail(caller)
  const p = caller.principal
  if (p.kind !== "session" && !(p.grant_classes ?? []).includes("mutate-own")) return fail({ status: 403, code: "auth.forbidden", message: "grant does not cover mutate-own" })
  const owned = await chiefOwnedBy(env, agent, p)
  if (!owned) return fail({ status: 403, code: "auth.forbidden", message: "only the chief's owner forwards peer messages" })
  const body = (await request.json().catch(() => null)) as { from?: unknown; text?: unknown; key?: unknown } | null
  const from = typeof body?.from === "string" ? body.from : ""
  const text = typeof body?.text === "string" ? body.text.trim() : ""
  const key = typeof body?.key === "string" ? body.key : ""
  if (!PEER_NAME.test(from) || !text || text.length > PEER_TEXT_MAX || !/^[A-Za-z0-9._:-]{1,128}$/.test(key)) {
    return fail({ status: 400, code: "validation.invalid", message: `body is {from: a hub name, text: 1 to ${PEER_TEXT_MAX} characters, key: 1 to 128 of A-Z a-z 0-9 . _ : -}` })
  }
  const conversation = chiefMainConversation(agent)
  const brain = env.CHIEF_BRAIN_DO.get(env.CHIEF_BRAIN_DO.idFromName(brainName(agent, conversation)))
  const r = await brain.peerNote({ agent, owner: owned.owner, conversation, from, text, key })
  return "skipped" in r ? fail({ status: 409, code: "chief_not_answering", message: `the chief does not answer now (${r.skipped})` }) : ok({ conversation, queued: r.queued })
}

/**
 * GET/POST /v1/chiefs/<agent>/github (chief-brain-cc/github.ts): the owner reads or changes the Chief's GitHub
 * login from Chief settings, with no turn. The answer is the status, never the token.
 */
const handleGithub = async (request: Request, env: Env, agent: string): Promise<Response> => {
  if (request.method !== "GET" && request.method !== "POST") return fail({ status: 405, code: "method_not_allowed", message: "GET or POST" })
  const caller = await callerOf(request, env, "read")
  if ("status" in caller) return fail(caller)
  const p = caller.principal
  if (p.kind !== "session" && !(p.grant_classes ?? []).includes("mutate-own")) return fail({ status: 403, code: "auth.forbidden", message: "grant does not cover mutate-own" })
  if (!(await chiefOwnedBy(env, agent, p))) return fail({ status: 403, code: "auth.forbidden", message: "only the chief's owner sees or changes its GitHub login" })
  const body = request.method === "GET" ? { action: "status" } : ((await request.json().catch(() => null)) as Record<string, unknown> | null)
  if (!body || typeof body !== "object" || Array.isArray(body) || typeof body.action !== "string" || /^github_|^wait$/.test(body.action)) {
    return fail({ status: 400, code: "validation.invalid", message: "body is {action: login | pat | mac | app | logout | status, ...}" })
  }
  const r = await githubOf(env, agent).ccGithub(agent, body, false)
  if (r.status === 200) return ok(r.json)
  const message = String((r.json as { error?: unknown } | null)?.error ?? "the GitHub call failed")
  return fail({ status: r.status, code: r.status === 503 ? "unavailable" : r.status === 400 ? "validation.invalid" : "upstream", message })
}
<<<<<<< ours

/**
 * The Chief's computer for its owner only (cmux issue 31488): a session of the chief's owner, or an install whose
 * grant covers mutate-own; never a member, never the Chief's own token. Read only: nothing here starts, wakes or
 * drives the VM, and no Freestyle key or token leaves the Worker.
 */
const computerPlanRefused = () => fail({ status: 403, code: "cloud.plan.required", message: "a Chief's computer needs cmux NEXT Plus, Pro, Max or Team", extra: { details: planRequiredDetails() } })

const handleComputer = async (request: Request, env: Env, agent: string, path: "computer" | "computer/screen"): Promise<Response> => {
  if (request.method !== "GET") return fail({ status: 405, code: "method_not_allowed", message: "GET" })
  const caller = await callerOf(request, env, "read")
  if ("status" in caller) return fail(caller)
  const p = caller.principal
  if (p.kind !== "session" && !(p.grant_classes ?? []).includes("mutate-own")) return fail({ status: 403, code: "auth.forbidden", message: "grant does not cover mutate-own" })
  // One answer for a Chief that does not exist and one the caller does not own: no existence probe.
  if (!(await chiefOwnedBy(env, agent, p))) return fail({ status: 404, code: "not_found", message: "no such chief" })
  const sandboxes = sandboxesOf(env, agent)
  if (path === "computer") return ok(await sandboxes.ccComputerStatus(agent, p.user!))
  if (!(await sandboxes.ccComputerEntitled(p.user!))) return computerPlanRefused()
  const shot = await sandboxes.ccComputerScreen(agent)
  if (shot.status !== 200) return fail({ status: shot.status, code: shot.status === 409 ? "computer.asleep" : shot.status === 404 ? "not_found" : "computer.unreachable", message: shot.error, ...(shot.state ? { extra: { state: shot.state } } : {}) })
  const bytes = Uint8Array.from(atob(shot.image), (c) => c.charCodeAt(0))
  return new Response(bytes, { headers: { "content-type": "image/jpeg", ...NO_STORE } })
}

/**
 * The person drives the Chief's computer (the control lease, sandbox-computer.ts): take over, hand back, and input
 * while they hold it. Only the owner's own signed-in session: an install grant (a Mac or a Chief acting with
 * mutate-own) is refused with computer.user_origin_required, so a Chief can never take its own computer from the
 * person or type as them. Anyone who is not the owner gets the same 404 as for no Chief.
 */
const handleComputerControl = async (request: Request, env: Env, agent: string, path: "computer/control" | "computer/input"): Promise<Response> => {
  if (request.method !== "POST") return fail({ status: 405, code: "method_not_allowed", message: "POST" })
  // `read` as the other owner-mutating Chief routes (brain PUT, github, peer): callerOf's risk class gates only install
  // grants, and every install grant is refused just below; a session passes any class, so the owner check is what holds.
  const caller = await callerOf(request, env, "read")
  if ("status" in caller) return fail(caller)
  const p = caller.principal
  if (p.kind !== "session" || p.agent !== undefined) return fail({ status: 403, code: "computer.user_origin_required", message: "only the owner's signed-in session takes over or drives the Chief's computer" })
  if (!(await chiefOwnedBy(env, agent, p))) return fail({ status: 404, code: "not_found", message: "no such chief" })
  const body = (await request.json().catch(() => null)) as Record<string, unknown> | null
  if (!body || typeof body !== "object" || Array.isArray(body)) return fail({ status: 400, code: "validation.invalid", message: "body is a JSON object" })
  const sandboxes = sandboxesOf(env, agent)
  // Driving the computer is for Plus, Pro, Max and Team (sandbox-plan.ts COMPUTER_PLANS); hand_back and provision (which
  // answers its own refusal) are not gated here.
  if (path === "computer/control" && body.action !== "take_over" && body.action !== "hand_back" && body.action !== "provision") return fail({ status: 400, code: "validation.invalid", message: "action must be take_over, hand_back or provision" })
  const ungated = path === "computer/control" && (body.action === "hand_back" || body.action === "provision")
  if (!ungated && !(await sandboxes.ccComputerEntitled(p.user!))) return computerPlanRefused()
  if (path === "computer/control") {
    if (body.action === "provision") {
      // A computer is a Chief sandbox at Freestyle: only where the Claude Code route is configured (vm.ts), never a
      // deployment without its key, snapshot or switch.
      if (!ccConfigured(env)) return fail({ status: 409, code: "computer.unavailable", message: "a Chief's computer is not available on this server" })
      const r = await sandboxes.ccComputerProvision(agent, p.user!)
      if (r.status === 200) return ok({ computer: r.computer })
      if (r.status === 202) return Response.json({ ok: true, value: { provisioning: true } }, { status: 202, headers: NO_STORE })
      return fail({ status: r.status, code: r.code, message: r.error })
    }
    const r = await sandboxes.ccComputerControl(agent, body.action as "take_over" | "hand_back")
    return r.status === 200 ? ok({ control: r.control }) : fail({ status: r.status, code: r.code, message: r.error })
  }
  const r = await sandboxes.ccComputerInput(agent, body)
  if (r.status === 200) return ok({ done: r.done, control: r.control })
  return fail({ status: r.status, code: r.code, message: r.error, ...(r.state ? { extra: { state: r.state } } : {}) })
}
=======

/**
 * The Chief's computer for its owner only (cmux issue 31488): a session of the chief's owner, or an install whose
 * grant covers mutate-own; never a member, never the Chief's own token. Read only: nothing here starts, wakes or
 * drives the VM, and no Freestyle key or token leaves the Worker.
 */
const computerPlanRefused = () => fail({ status: 403, code: "cloud.plan.required", message: "a Chief's computer needs cmux NEXT Plus, Pro or Max", extra: { details: planRequiredDetails() } })

const handleComputer = async (request: Request, env: Env, agent: string, path: "computer" | "computer/screen"): Promise<Response> => {
  if (request.method !== "GET") return fail({ status: 405, code: "method_not_allowed", message: "GET" })
  const caller = await callerOf(request, env, "read")
  if ("status" in caller) return fail(caller)
  const p = caller.principal
  if (p.kind !== "session" && !(p.grant_classes ?? []).includes("mutate-own")) return fail({ status: 403, code: "auth.forbidden", message: "grant does not cover mutate-own" })
  // One answer for a Chief that does not exist and one the caller does not own: no existence probe.
  if (!(await chiefOwnedBy(env, agent, p))) return fail({ status: 404, code: "not_found", message: "no such chief" })
  const sandboxes = sandboxesOf(env, agent)
  if (path === "computer") return ok(await sandboxes.ccComputerStatus(agent, p.user!))
  if (!(await sandboxes.ccComputerEntitled(p.user!))) return computerPlanRefused()
  const shot = await sandboxes.ccComputerScreen(agent)
  if (shot.status !== 200) return fail({ status: shot.status, code: shot.status === 409 ? "computer.asleep" : shot.status === 404 ? "not_found" : "computer.unreachable", message: shot.error, ...(shot.state ? { extra: { state: shot.state } } : {}) })
  const bytes = Uint8Array.from(atob(shot.image), (c) => c.charCodeAt(0))
  return new Response(bytes, { headers: { "content-type": "image/jpeg", ...NO_STORE } })
}

/**
 * The person drives the Chief's computer (the control lease, sandbox-computer.ts): take over, hand back, and input
 * while they hold it. Only the owner's own signed-in session: an install grant (a Mac or a Chief acting with
 * mutate-own) is refused with computer.user_origin_required, so a Chief can never take its own computer from the
 * person or type as them. Anyone who is not the owner gets the same 404 as for no Chief.
 */
const handleComputerControl = async (request: Request, env: Env, agent: string, path: "computer/control" | "computer/input"): Promise<Response> => {
  if (request.method !== "POST") return fail({ status: 405, code: "method_not_allowed", message: "POST" })
  // `read` as the other owner-mutating Chief routes (brain PUT, github, peer): callerOf's risk class gates only install
  // grants, and every install grant is refused just below; a session passes any class, so the owner check is what holds.
  const caller = await callerOf(request, env, "read")
  if ("status" in caller) return fail(caller)
  const p = caller.principal
  if (p.kind !== "session" || p.agent !== undefined) return fail({ status: 403, code: "computer.user_origin_required", message: "only the owner's signed-in session takes over or drives the Chief's computer" })
  if (!(await chiefOwnedBy(env, agent, p))) return fail({ status: 404, code: "not_found", message: "no such chief" })
  const body = (await request.json().catch(() => null)) as Record<string, unknown> | null
  if (!body || typeof body !== "object" || Array.isArray(body)) return fail({ status: 400, code: "validation.invalid", message: "body is a JSON object" })
  const sandboxes = sandboxesOf(env, agent)
  // Driving the computer is for Plus, Pro and Max (sandbox-plan.ts COMPUTER_PLANS); hand_back and provision (which
  // answers its own refusal) are not gated here.
  if (path === "computer/control" && body.action !== "take_over" && body.action !== "hand_back" && body.action !== "provision") return fail({ status: 400, code: "validation.invalid", message: "action must be take_over, hand_back or provision" })
  const ungated = path === "computer/control" && (body.action === "hand_back" || body.action === "provision")
  if (!ungated && !(await sandboxes.ccComputerEntitled(p.user!))) return computerPlanRefused()
  if (path === "computer/control") {
    if (body.action === "provision") {
      // A computer is a Chief sandbox at Freestyle: only where the Claude Code route is configured (vm.ts), never a
      // deployment without its key, snapshot or switch.
      if (!ccConfigured(env)) return fail({ status: 409, code: "computer.unavailable", message: "a Chief's computer is not available on this server" })
      const r = await sandboxes.ccComputerProvision(agent, p.user!)
      if (r.status === 200) return ok({ computer: r.computer })
      if (r.status === 202) return Response.json({ ok: true, value: { provisioning: true } }, { status: 202, headers: NO_STORE })
      return fail({ status: r.status, code: r.code, message: r.error })
    }
    const r = await sandboxes.ccComputerControl(agent, body.action as "take_over" | "hand_back")
    return r.status === 200 ? ok({ control: r.control }) : fail({ status: r.status, code: r.code, message: r.error })
  }
  const r = await sandboxes.ccComputerInput(agent, body)
  if (r.status === 200) return ok({ done: r.done, control: r.control })
  return fail({ status: r.status, code: r.code, message: r.error, ...(r.state ? { extra: { state: r.state } } : {}) })
}
>>>>>>> theirs
