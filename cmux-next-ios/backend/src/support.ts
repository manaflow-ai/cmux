/**
 * Support chat (PROTOCOL.md "Support chat"): a signed-in user's one thread per build space with the cmux support
 * agent. The user posts from the app; the agent is told by email (Resend, to SUPPORT_INBOX, the address the app's
 * feedback form has always used) and answers by replying to it (this Worker's `email` handler) or through the
 * bridge route; each answer is pushed to the user's phones with
 * fixed text. Behind SUPPORT_CHAT_ENABLED. Errors here are `{"error": code, "message": text}`, the support
 * contract's own shape. Nothing here logs a message body, a name or an address.
 */
import type { Caller } from "./auth.ts"
import type { Env } from "./env.ts"
import { apnsConfig, sendSupportReply } from "./push.ts"
import { openStore, vitessConn } from "./store.ts"
import { userDisplayName } from "./stack.ts"
import { bareAddress, messageId, messageText, replyAddress, sameSecret, stripReply, verifyReplyAddress } from "./support-mail.ts"
import {
  memorySupportStore,
  mysqlSupportStore,
  type NewSupportAttachment,
  type SupportMessage,
  type SupportStore,
  type SupportThread
} from "./support-store.ts"

export const SUPPORT_CAPABILITY = "support-chat-v1"
/** A user message's body, in UTF-16 code units (Swift `body.utf16.count`). */
export const MAX_USER_BODY = 4000
/** An agent reply is cut to this many UTF-16 code units. */
export const MAX_SUPPORT_BODY = 16_000
export const MAX_ATTACHMENTS = 3
export const MAX_ATTACHMENT_BYTES = 1_572_864
/** A post's whole JSON body: three attachments in base64 plus the text, with room for the JSON around them. */
const MAX_POST_BYTES = 7 * 1024 * 1024
const MAX_INBOUND_BYTES = 10 * 1024 * 1024
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/
const BRIDGE_CLIENT_ID = /^[A-Za-z0-9._:-]{1,128}$/

/** Accepted attachment types and the leading bytes each must start with (no other type is stored or served). */
const ATTACHMENT_TYPES: Record<string, (b: Uint8Array) => boolean> = {
  "image/png": (b) => starts(b, [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
  "image/jpeg": (b) => starts(b, [0xff, 0xd8, 0xff]),
  "image/gif": (b) => starts(b, [0x47, 0x49, 0x46, 0x38]),
  "image/webp": (b) => starts(b, [0x52, 0x49, 0x46, 0x46]) && starts(b.subarray(8), [0x57, 0x45, 0x42, 0x50]),
  "image/heic": (b) => isoBox(b),
  "image/heif": (b) => isoBox(b),
  "application/pdf": (b) => starts(b, [0x25, 0x50, 0x44, 0x46, 0x2d])
}
const starts = (b: Uint8Array, magic: ReadonlyArray<number>) => b.length >= magic.length && magic.every((m, i) => b[i] === m)
/** HEIC/HEIF: an ISO base media file, `ftyp` at offset 4. */
const isoBox = (b: Uint8Array) => starts(b.subarray(4), [0x66, 0x74, 0x79, 0x70])

export const supportEnabled = (env: Pick<Env, "SUPPORT_CHAT_ENABLED">) => env.SUPPORT_CHAT_ENABLED === "true"

class SupportError extends Error {
  constructor(
    readonly status: number,
    readonly code: string,
    message: string
  ) {
    super(message)
  }
}

const json = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status, headers: { "content-type": "application/json", "cache-control": "no-store" } })
const fail = (status: number, code: string, message: string) => {
  const res = json({ error: code, message }, status)
  if (status === 429) res.headers.set("retry-after", "60")
  return res
}
const disabled = () => fail(404, "support_disabled", "support chat is not available")

export const openSupportStore = async (env: Env): Promise<SupportStore> => {
  if (env.PS_MYSQL) return mysqlSupportStore(await vitessConn(env.PS_MYSQL))
  if (env.ENVIRONMENT === "test" || env.ENVIRONMENT === "local") return memorySupportStore()
  throw new Error("no database binding")
}

const withSupport = async <T>(env: Env, ctx: ExecutionContext, f: (s: SupportStore) => Promise<T>): Promise<T> => {
  const store = await openSupportStore(env)
  try {
    return await f(store)
  } finally {
    ctx.waitUntil(store.close().catch(() => {}))
  }
}

/** The PROTOCOL.md Message object. */
export const wireMessage = (m: SupportMessage) => ({
  id: m.id,
  clientId: m.clientId,
  role: m.role,
  body: m.body,
  attachments: m.attachments.map((a) => ({ id: a.id, name: a.name, mime: a.mime, size: a.size })),
  createdAt: m.createdAt
})

const readBodyAtMost = async (req: Request, maxBytes: number): Promise<Uint8Array | null> => {
  const declared = Number(req.headers.get("content-length"))
  if (Number.isFinite(declared) && declared > maxBytes) return null
  if (!req.body) return new Uint8Array()
  const reader = req.body.getReader()
  const parts: Array<Uint8Array> = []
  let total = 0
  for (;;) {
    const { done, value } = await reader.read()
    if (done) break
    total += value.byteLength
    if (total > maxBytes) {
      await reader.cancel()
      return null
    }
    parts.push(value)
  }
  const out = new Uint8Array(total)
  let at = 0
  for (const p of parts) {
    out.set(p, at)
    at += p.byteLength
  }
  return out
}

const readObject = async (req: Request, maxBytes: number): Promise<Record<string, unknown>> => {
  const bytes = await readBodyAtMost(req, maxBytes)
  if (!bytes) throw new SupportError(413, "payload_too_large", "request body is too large")
  try {
    const v = JSON.parse(new TextDecoder().decode(bytes)) as unknown
    if (typeof v === "object" && v !== null && !Array.isArray(v)) return v as Record<string, unknown>
  } catch {}
  throw new SupportError(400, "bad_request", "body must be a JSON object")
}

/** A file name safe to store and show: no path, no control characters, at most 255 characters. */
const fileName = (v: unknown): string | null => {
  if (typeof v !== "string") return null
  const name = (v.split(/[/\\]/).pop() ?? "").replace(/[\u0000-\u001f\u007f]/g, "").trim().slice(0, 255)
  return name && name !== "." && name !== ".." ? name : null
}

/** Validates and decodes the post's attachments (PROTOCOL.md limits). */
export const parseAttachments = (v: unknown): Array<NewSupportAttachment> => {
  if (v === undefined || v === null) return []
  if (!Array.isArray(v)) throw new SupportError(400, "bad_attachments", "attachments must be an array")
  if (v.length > MAX_ATTACHMENTS) throw new SupportError(400, "too_many_attachments", `at most ${MAX_ATTACHMENTS} attachments`)
  return v.map((a: unknown) => {
    if (typeof a !== "object" || a === null) throw new SupportError(400, "bad_attachment", "an attachment must be an object")
    const { name: rawName, mime: rawMime, dataBase64 } = a as Record<string, unknown>
    const name = fileName(rawName)
    if (!name) throw new SupportError(400, "bad_attachment", "an attachment needs a name")
    const mime = typeof rawMime === "string" ? rawMime.trim().toLowerCase() : ""
    const matches = ATTACHMENT_TYPES[mime]
    if (!matches) throw new SupportError(400, "unsupported_attachment_type", "attachments must be images or PDF")
    if (typeof dataBase64 !== "string" || !dataBase64) throw new SupportError(400, "bad_attachment", "an attachment needs dataBase64")
    // Refused before decoding: base64 is 4 characters per 3 bytes.
    if (dataBase64.length > Math.ceil(MAX_ATTACHMENT_BYTES / 3) * 4 + 4) throw new SupportError(413, "attachment_too_large", "an attachment is larger than 1.5 MB")
    let bytes: Uint8Array
    try {
      bytes = Uint8Array.from(atob(dataBase64.replace(/\s/g, "")), (c) => c.charCodeAt(0))
    } catch {
      throw new SupportError(400, "bad_attachment", "dataBase64 is not base64")
    }
    if (bytes.byteLength === 0) throw new SupportError(400, "bad_attachment", "an attachment is empty")
    if (bytes.byteLength > MAX_ATTACHMENT_BYTES) throw new SupportError(413, "attachment_too_large", "an attachment is larger than 1.5 MB")
    if (!matches(bytes)) throw new SupportError(400, "unsupported_attachment_type", "the attachment's content is not its mime type")
    return { name, mime, bytes }
  })
}

/** The app version for the agent's email: `X-Cmux-App-Version`, else a `cmux.../<version>` User-Agent. */
const appVersionOf = (req: Request): string | null => {
  const header = req.headers.get("x-cmux-app-version")?.trim()
  if (header && /^[0-9A-Za-z.()_ +-]{1,40}$/.test(header)) return header
  const ua = /^(cmux[^/\s]*\/[0-9A-Za-z._-]{1,32})/i.exec(req.headers.get("user-agent") ?? "")
  return ua ? ua[1]! : null
}

const toBase64 = (b: Uint8Array) => {
  let s = ""
  for (let i = 0; i < b.length; i += 0x8000) s += String.fromCharCode(...b.subarray(i, i + 0x8000))
  return btoa(s)
}

/** Where a user message is emailed: the feedback inbox the web feedback form sends to (web/app/api/feedback/route.ts). */
export const SUPPORT_INBOX = "feedback@manaflow.com"
const RESEND_URL = "https://api.resend.com/emails"

/**
 * The notification the agent gets for a user message, as a Resend email: the message, the account's display name
 * and app version. With a reply address, a reply to it lands in the user's chat; without one, it does not.
 */
export const agentNotification = (input: {
  from: string
  to: string
  replyTo: string | null
  displayName: string | null
  appVersion: string | null
  body: string
  attachments: ReadonlyArray<NewSupportAttachment>
}) => {
  const who = (input.displayName ?? "").replace(/[\u0000-\u001f\u007f]/g, " ").trim().slice(0, 80)
  const footer = input.replyTo ? "Reply to this email to answer in the app." : "Email replies do not reach the app yet: answer through the support bridge."
  return {
    from: `cmux Support <${input.from}>`,
    to: [input.to],
    ...(input.replyTo ? { reply_to: input.replyTo } : {}),
    subject: `cmux support: ${who || "a cmux user"}`,
    text: [input.body, "", "---", `Account: ${who || "(no display name)"}`, `App version: ${input.appVersion ?? "unknown"}`, footer].join("\n"),
    ...(input.attachments.length
      ? { attachments: input.attachments.map((a) => ({ filename: a.name, content: toBase64(a.bytes), content_type: a.mime })) }
      : {})
  }
}

const notifyAgent = async (env: Env, caller: Caller, thread: SupportThread, body: string, attachments: ReadonlyArray<NewSupportAttachment>, appVersion: string | null) => {
  if (!env.RESEND_API_KEY || !env.SUPPORT_FROM_ADDRESS) {
    console.log(JSON.stringify({ msg: "support email not configured" }))
    return
  }
  try {
    const displayName = await userDisplayName(env, caller).catch(() => null)
    const replyTo = env.SUPPORT_REPLY_SECRET && env.SUPPORT_REPLY_DOMAIN ? await replyAddress(env.SUPPORT_REPLY_SECRET, env.SUPPORT_REPLY_DOMAIN, thread.id) : null
    const mail = agentNotification({ from: env.SUPPORT_FROM_ADDRESS, to: env.SUPPORT_AGENT_ADDRESS || SUPPORT_INBOX, replyTo, displayName, appVersion, body, attachments })
    const res = await fetch(RESEND_URL, {
      method: "POST",
      headers: { authorization: `Bearer ${env.RESEND_API_KEY}`, "content-type": "application/json" },
      body: JSON.stringify(mail)
    })
    if (!res.ok) throw new Error(`resend ${res.status}`)
    console.log(JSON.stringify({ msg: "support email sent", attachments: attachments.length, reply: replyTo !== null }))
  } catch (e) {
    console.log(JSON.stringify({ msg: "support email failed", error: String(e).slice(0, 200) }))
  }
}

/** Pushes a support reply to the thread owner's phones in the thread's space (fixed text, push.ts). */
export const pushSupportReply = async (env: Env, thread: SupportThread, message: SupportMessage): Promise<number> => {
  const config = apnsConfig(env)
  if (!config) return 0
  const store = await openStore(env)
  try {
    const targets = await store.listOwnerPush(thread.space, thread.ownerUserId)
    const results = await sendSupportReply(config, targets, { threadId: thread.id, messageId: message.id }, Date.now())
    const dropped = results.filter((r) => r.outcome === "drop_target").map((r) => r.token)
    if (dropped.length) await store.dropPushTokens(thread.space, dropped)
    const sent = results.filter((r) => r.outcome === "sent").length
    console.log(JSON.stringify({ msg: "support reply pushed", targets: targets.length, sent }))
    return sent
  } catch (e) {
    console.log(JSON.stringify({ msg: "support reply push failed", error: String(e).slice(0, 200) }))
    return 0
  } finally {
    await store.close().catch(() => {})
  }
}

const limit = async (binding: RateLimit | undefined, key: string) => {
  if (!binding) return
  const { success } = await binding.limit({ key })
  if (!success) throw new SupportError(429, "rate_limited", "too many support messages; try again in a minute")
}

const guard = async (f: () => Promise<Response>): Promise<Response> => {
  try {
    return await f()
  } catch (e) {
    if (e instanceof SupportError) return fail(e.status, e.code, e.message)
    throw e
  }
}

/**
 * The signed-in routes (`/v1/support/thread`, `/v1/support/messages`, `/v1/support/attachments/:id`), after
 * Stack auth. Null when `path` is not one of them.
 */
export const supportRoutes = (
  req: Request,
  env: Env,
  ctx: ExecutionContext,
  path: string,
  who: { caller: Caller; owner: string; space: string }
): Promise<Response> | null => {
  const attachment = /^\/v1\/support\/attachments\/([^/]+)$/.exec(path)
  if (path !== "/v1/support/thread" && path !== "/v1/support/messages" && !attachment) return null
  return guard(async () => {
    if (!supportEnabled(env)) return disabled()
    const method = req.method
    if (path === "/v1/support/thread" && method === "GET") {
      const after = new URL(req.url).searchParams.get("after")
      if (after !== null && !UUID.test(after.toLowerCase())) throw new SupportError(400, "bad_after", "after must be a message id")
      return withSupport(env, ctx, async (s) => {
        const thread = await s.thread(who.space, who.owner)
        const messages = await s.messages(thread.id, after ?? undefined)
        return json({ thread: { id: thread.id, status: thread.status }, messages: messages.map(wireMessage) })
      })
    }
    if (path === "/v1/support/messages" && method === "POST") {
      await limit(env.SUPPORT_LIMIT, who.owner)
      const b = await readObject(req, MAX_POST_BYTES)
      const clientId = typeof b.clientId === "string" ? b.clientId.toLowerCase() : ""
      if (!UUID.test(clientId)) throw new SupportError(400, "bad_client_id", "clientId must be a UUID")
      if (typeof b.body !== "string" || !b.body.trim()) throw new SupportError(400, "body_empty", "body must not be empty")
      if (b.body.length > MAX_USER_BODY) throw new SupportError(400, "body_too_long", `body is longer than ${MAX_USER_BODY} characters`)
      const body = b.body
      const attachments = parseAttachments(b.attachments)
      const appVersion = appVersionOf(req)
      return withSupport(env, ctx, async (s) => {
        const thread = await s.thread(who.space, who.owner)
        const r = await s.addMessage(thread.id, { clientId, role: "user", body, attachments })
        if (r.created) ctx.waitUntil(notifyAgent(env, who.caller, thread, body, attachments, appVersion))
        return json(wireMessage(r.message), r.created ? 201 : 200)
      })
    }
    if (attachment && method === "GET") {
      const id = attachment[1]!.toLowerCase()
      const found = UUID.test(id) ? await withSupport(env, ctx, (s) => s.attachment(who.space, who.owner, id)) : undefined
      if (!found) return fail(404, "not_found", "no such attachment")
      return new Response(found.bytes, {
        headers: {
          "content-type": found.meta.mime,
          "content-length": String(found.bytes.byteLength),
          "content-disposition": `inline; filename*=UTF-8''${encodeURIComponent(found.meta.name)}`,
          "cache-control": "private, no-store",
          "x-content-type-options": "nosniff",
          "content-security-policy": "sandbox; default-src 'none'"
        }
      })
    }
    return fail(405, "method_not_allowed", "method not allowed")
  })
}

/** `POST /v1/support/agent/replies`: the agent's bridge (an iMessage watcher on the agent's Mac). Bearer SUPPORT_BRIDGE_SECRET. */
export const supportBridge = (req: Request, env: Env, ctx: ExecutionContext): Promise<Response> =>
  guard(async () => {
    if (!supportEnabled(env)) return disabled()
    if (req.method !== "POST") return fail(405, "method_not_allowed", "method not allowed")
    const given = /^Bearer\s+(.+)$/i.exec(req.headers.get("authorization") ?? "")?.[1]?.trim() ?? ""
    if (!env.SUPPORT_BRIDGE_SECRET || !given || !sameSecret(given, env.SUPPORT_BRIDGE_SECRET)) return fail(401, "unauthorized", "bridge secret required")
    const b = await readObject(req, 256 * 1024)
    const threadId = typeof b.threadId === "string" ? b.threadId.toLowerCase() : ""
    if (!UUID.test(threadId)) throw new SupportError(400, "bad_thread_id", "threadId must be a thread id")
    if (typeof b.clientId !== "string" || !BRIDGE_CLIENT_ID.test(b.clientId)) throw new SupportError(400, "bad_client_id", "clientId must be 1 to 128 of A-Z a-z 0-9 . _ : -")
    if (typeof b.body !== "string" || !b.body.trim()) throw new SupportError(400, "body_empty", "body must not be empty")
    const body = b.body.trim().slice(0, MAX_SUPPORT_BODY)
    const clientId = b.clientId
    return withSupport(env, ctx, async (s) => {
      const thread = await s.threadById(threadId)
      if (!thread) return fail(404, "thread_not_found", "no such thread")
      const r = await s.addMessage(thread.id, { clientId, role: "support", body, attachments: [] })
      if (r.created) ctx.waitUntil(pushSupportReply(env, thread, r.message))
      return json(wireMessage(r.message), r.created ? 201 : 200)
    })
  })

const readRaw = async (stream: ReadableStream<Uint8Array>, max: number): Promise<Uint8Array> => {
  const reader = stream.getReader()
  const parts: Array<Uint8Array> = []
  let total = 0
  for (;;) {
    const { done, value } = await reader.read()
    if (done) break
    // Past the cap the rest is attachments the reply does not need; the text parts come first.
    if (total + value.byteLength > max) {
      parts.push(value.subarray(0, max - total))
      total = max
      await reader.cancel().catch(() => {})
      break
    }
    parts.push(value)
    total += value.byteLength
  }
  const out = new Uint8Array(total)
  let at = 0
  for (const p of parts) {
    out.set(p, at)
    at += p.byteLength
  }
  return out
}

const sha256Hex = async (text: string) =>
  Array.from(new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(text))), (b) => b.toString(16).padStart(2, "0")).join("")

/**
 * The Worker's `email` handler: the agent's reply to a notification. Accepted only when the recipient is a reply
 * address this Worker made (src/support-mail.ts) and the envelope sender is one of SUPPORT_AGENT_SENDERS; the
 * stored text is what the agent wrote, without quoted history or signature. Anything else is rejected.
 */
export const supportEmail = async (message: ForwardableEmailMessage, env: Env): Promise<void> => {
  const reject = (reason: string) => {
    console.log(JSON.stringify({ msg: "support reply rejected", reason }))
    message.setReject(reason)
  }
  if (!supportEnabled(env)) return reject("support chat is disabled")
  if (!env.SUPPORT_REPLY_SECRET || !env.SUPPORT_REPLY_DOMAIN) return reject("support replies are not configured")
  const threadId = await verifyReplyAddress(env.SUPPORT_REPLY_SECRET, env.SUPPORT_REPLY_DOMAIN, message.to)
  if (!threadId) return reject("unknown recipient")
  const senders = (env.SUPPORT_AGENT_SENDERS ?? "")
    .split(",")
    .map((s) => s.trim().toLowerCase())
    .filter(Boolean)
  if (!senders.includes(bareAddress(message.from))) return reject("sender not allowed")
  const raw = await readRaw(message.raw, MAX_INBOUND_BYTES)
  const body = stripReply(messageText(raw)).slice(0, MAX_SUPPORT_BODY)
  if (!body) return reject("empty reply")
  // A redelivered email has the same Message-ID: it is stored once.
  const clientId = `email-${(await sha256Hex(messageId(raw) ?? new TextDecoder().decode(raw))).slice(0, 32)}`
  const store = await openSupportStore(env)
  let stored: { thread: SupportThread; message: SupportMessage; created: boolean } | undefined
  try {
    const thread = await store.threadById(threadId)
    if (thread) {
      const r = await store.addMessage(thread.id, { clientId, role: "support", body, attachments: [] })
      stored = { thread, ...r }
    }
  } finally {
    await store.close().catch(() => {})
  }
  if (!stored) return reject("unknown thread")
  console.log(JSON.stringify({ msg: "support reply stored", created: stored.created }))
  if (stored.created) await pushSupportReply(env, stored.thread, stored.message)
}

/** Account deletion (DELETE /v1/me): the owner's support threads go with it. */
export const deleteSupportOwner = async (env: Env, ctx: ExecutionContext, owner: string, scope: { space: string } | "all"): Promise<number> =>
  supportEnabled(env) ? withSupport(env, ctx, (s) => s.deleteOwner(owner, scope)) : 0
