import { exportPKCS8, generateKeyPair } from "jose"
import { createExecutionContext, waitOnExecutionContext } from "cloudflare:test"
import { env } from "cloudflare:workers"
import { afterEach, describe, expect, it, vi } from "vitest"
import worker from "../src/index.ts"
import { SUPPORT_REPLY_BODY, SUPPORT_REPLY_KIND, SUPPORT_REPLY_TITLE } from "../src/push.ts"
import { htmlText, messageText, replyAddress, stripReply, verifyReplyAddress } from "../src/support-mail.ts"
import { call, register, token } from "./helpers.ts"

// PROTOCOL.md "Support chat". Every test uses its own users (the memory store is shared per isolate).

afterEach(() => {
  vi.restoreAllMocks()
  routes.length = 0
})

/** One fetch spy for the file: each test adds the hosts it fakes (Resend, APNs); everything else is real. */
type Handle = (req: Request, m: RegExpExecArray) => Promise<Response | null>
/** A handle answering null passes the request to the next route. */
const routes: Array<{ match: RegExp; handle: Handle }> = []
const fakeFetch = (match: RegExp, handle: Handle) => {
  if (routes.length === 0) {
    const realFetch = globalThis.fetch
    vi.spyOn(globalThis, "fetch").mockImplementation(async (input, init) => {
      const req = input instanceof Request ? input : new Request(String(input), init)
      for (const r of routes) {
        const m = r.match.exec(req.url)
        const res = m ? await r.handle(req.clone(), m) : null
        if (res) return res
      }
      return realFetch(input, init)
    })
  }
  routes.push({ match, handle })
}

const SECRET = "test-reply-secret"
const DOMAIN = "reply.example.test"
const AGENT = "agent@example.test"
const BRIDGE = "bridge-secret-for-tests"

type Mail = Record<string, any>
/** The support Worker env: the flag on, a fake Resend that records each email sent with this env's key, and fake addresses. */
const supportEnv = (over: Record<string, unknown> = {}) => {
  const mails: Array<Mail> = []
  const key = `re_test_${crypto.randomUUID().slice(0, 8)}`
  fakeFetch(/^https:\/\/api\.resend\.com\/emails$/, async (req) => {
    if (req.headers.get("authorization") !== `Bearer ${key}`) return null
    mails.push((await req.json()) as Mail)
    return Response.json({ id: "m" })
  })
  const e = {
    ...env,
    SUPPORT_CHAT_ENABLED: "true",
    SUPPORT_REPLY_SECRET: SECRET,
    SUPPORT_REPLY_DOMAIN: DOMAIN,
    SUPPORT_FROM_ADDRESS: `support@${DOMAIN}`,
    RESEND_API_KEY: key,
    SUPPORT_AGENT_SENDERS: ` ${AGENT.toUpperCase()} , other-agent@example.test`,
    SUPPORT_BRIDGE_SECRET: BRIDGE,
    ...over
  }
  return { env: e, mails }
}

const user = () => `sup-${crypto.randomUUID().slice(0, 8)}`

const send = async (e: object, method: string, path: string, opts: { tok?: string; body?: unknown; raw?: string; headers?: Record<string, string> } = {}) => {
  const ctx = createExecutionContext()
  const res = await worker.fetch(
    new Request(`https://api.test${path}`, {
      method,
      headers: { "content-type": "application/json", ...(opts.tok ? { authorization: `Bearer ${opts.tok}` } : {}), ...opts.headers },
      ...(opts.raw !== undefined ? { body: opts.raw } : opts.body === undefined ? {} : { body: JSON.stringify(opts.body) })
    }),
    e as unknown as Parameters<typeof worker.fetch>[1],
    ctx
  )
  await waitOnExecutionContext(ctx)
  const type = res.headers.get("content-type") ?? ""
  return { status: res.status, headers: res.headers, json: type.startsWith("application/json") ? ((await res.json()) as any) : undefined, bytes: type.startsWith("application/json") ? undefined : new Uint8Array(await res.arrayBuffer()) }
}

const post = (e: object, tok: string, body: Record<string, unknown>, headers?: Record<string, string>) => send(e, "POST", "/v1/support/messages", { tok, body, ...(headers ? { headers } : {}) })
const msg = (body: string, extra: Record<string, unknown> = {}) => ({ clientId: crypto.randomUUID(), body, ...extra })
const b64 = (bytes: Uint8Array) => btoa(String.fromCharCode(...bytes))
const PNG = new Uint8Array([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 1, 2, 3, 4])
const PDF = new TextEncoder().encode("%PDF-1.7\n%test\n")

/** An inbound email as the Email Routing runtime hands it to the Worker. */
const inbound = (to: string, from: string, raw: string) => {
  const m = {
    from,
    to,
    raw: new Response(raw).body!,
    rawSize: raw.length,
    headers: new Headers(),
    rejected: undefined as string | undefined,
    setReject(reason: string) {
      m.rejected = reason
    },
    forward: async () => ({}),
    reply: async () => ({})
  }
  return m
}
const receive = async (e: object, m: ReturnType<typeof inbound>) => {
  const ctx = createExecutionContext()
  await worker.email!(m as unknown as ForwardableEmailMessage, e as unknown as Parameters<typeof worker.fetch>[1], ctx)
  await waitOnExecutionContext(ctx)
  return m.rejected
}
const appleReply = (to: string, text: string, id = `<${crypto.randomUUID()}@example.test>`) =>
  [
    `From: Agent <${AGENT}>`,
    `To: ${to}`,
    "Subject: Re: cmux support",
    `Message-ID: ${id}`,
    "Content-Type: text/plain; charset=utf-8",
    "Content-Transfer-Encoding: quoted-printable",
    "",
    text,
    "",
    "Sent from my iPhone",
    "",
    "> On Dec 19, 2026, at 10:00, cmux Support <support@reply.example.test> wrote:",
    ">",
    "> The app crashes when I open a terminal.",
    ""
  ].join("\r\n")

/** APNs answering 200, recording each send's headers and body. */
const apns = async () => {
  const { privateKey } = await generateKeyPair("ES256", { extractable: true })
  const keys = { APNS_KEY_P8: await exportPKCS8(privateKey), APNS_KEY_ID: "KEY123", APNS_TEAM_ID: "TEAM123" }
  const sent: Array<{ token: string; headers: Headers; body: any }> = []
  fakeFetch(/^https:\/\/api(?:\.sandbox)?\.push\.apple\.com\/3\/device\/(.+)$/, async (req, m) => {
    sent.push({ token: m[1]!, headers: req.headers, body: await req.json() })
    return new Response(null, { status: 200 })
  })
  return { keys, sent }
}

/** A user with one phone registered for pushes (stable space). */
const phoneUser = async () => {
  const sub = user()
  const tok = await token(sub)
  const phone = await register(tok, "phone", `personal-${sub}`)
  const pushToken = crypto.randomUUID().replace(/-/g, "").padEnd(64, "a")
  expect((await call("PUT", `/v1/devices/${phone}/push`, tok, { token: pushToken, environment: "production", topic: "dev.cmux.mobile", kinds: ["question"] })).status).toBe(200)
  return { sub, tok, pushToken }
}

describe("support chat is behind SUPPORT_CHAT_ENABLED", () => {
  it("answers 404 support_disabled on every route, and rejects inbound mail, when the flag is absent", async () => {
    const tok = await token(user())
    const off = { ...supportEnv().env, SUPPORT_CHAT_ENABLED: undefined }
    expect(await send(off, "GET", "/v1/support/thread", { tok })).toMatchObject({ status: 404, json: { error: "support_disabled" } })
    expect(await post(off, tok, msg("hello"))).toMatchObject({ status: 404, json: { error: "support_disabled" } })
    expect(await send(off, "GET", `/v1/support/attachments/${crypto.randomUUID()}`, { tok })).toMatchObject({ status: 404, json: { error: "support_disabled" } })
    expect(await send(off, "POST", "/v1/support/agent/replies", { headers: { authorization: `Bearer ${BRIDGE}` }, body: {} })).toMatchObject({ status: 404, json: { error: "support_disabled" } })
    const to = await replyAddress(SECRET, DOMAIN, crypto.randomUUID())
    expect(await receive(off, inbound(to, AGENT, appleReply(to, "hi")))).toBe("support chat is disabled")
    // The default test env (no flag) is the same, and health does not advertise it.
    expect((await call("GET", "/v1/support/thread", tok)).status).toBe(404)
    expect((await call("GET", "/v1/health", undefined)).json.capabilities).not.toContain("support-chat-v1")
    expect((await send(supportEnv().env, "GET", "/v1/health")).json.capabilities).toContain("support-chat-v1")
  })

  it("still needs a Stack token on the user routes", async () => {
    expect((await send(supportEnv().env, "GET", "/v1/support/thread")).status).toBe(401)
  })
})

describe("POST /v1/support/messages", () => {
  it("stores a message, returns the same one for a repeated clientId, and emails the agent once", async () => {
    const sub = user()
    const tok = await token(sub)
    const { env: e, mails } = supportEnv({ STACK_TEST_NAMES: JSON.stringify({ [sub]: "Alice Example" }) })
    const body = msg("The terminal goes blank after I unlock my phone.", { attachments: [{ name: "../shot.png", mime: "image/png", dataBase64: b64(PNG) }] })
    const first = await post(e, tok, body, { "x-cmux-app-version": "1.4.2 (812)" })
    expect(first.status).toBe(201)
    expect(first.json).toEqual({
      id: expect.stringMatching(/^[0-9a-f-]{36}$/),
      clientId: body.clientId,
      role: "user",
      body: body.body,
      attachments: [{ id: expect.stringMatching(/^[0-9a-f-]{36}$/), name: "shot.png", mime: "image/png", size: PNG.length }],
      createdAt: expect.stringMatching(/^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z$/)
    })
    const again = await post(e, tok, body)
    expect(again).toMatchObject({ status: 200, json: { id: first.json.id, clientId: body.clientId } })

    const thread = await send(e, "GET", "/v1/support/thread", { tok })
    expect(thread.status).toBe(200)
    expect(thread.json.thread).toEqual({ id: expect.stringMatching(/^[0-9a-f-]{36}$/), status: "open" })
    expect(thread.json.messages).toEqual([first.json])

    expect(mails).toHaveLength(1)
    const mail = mails[0]!
    expect(mail.from).toBe(`cmux Support <support@${DOMAIN}>`)
    // The feedback inbox the web feedback form sends to.
    expect(mail.to).toEqual(["feedback@manaflow.com"])
    expect(await verifyReplyAddress(SECRET, DOMAIN, mail.reply_to)).toBe(thread.json.thread.id)
    expect(mail.reply_to).toMatch(/^support\+[0-9a-f]{32}-[a-z2-7]{22}@reply\.example\.test$/)
    expect(mail.reply_to.split("@")[0].length).toBeLessThanOrEqual(64)
    expect(mail.subject).toBe("cmux support: Alice Example")
    expect(mail.text).toContain(body.body)
    expect(mail.text).toContain("Account: Alice Example")
    expect(mail.text).toContain("App version: 1.4.2 (812)")
    // Nothing that identifies the account beyond its display name.
    expect(mail.text).not.toContain(sub)
    expect(mail.text).not.toContain(thread.json.thread.id)
    expect(mail.text).toContain("Reply to this email to answer in the app.")
    expect(mail.attachments).toEqual([{ filename: "shot.png", content: b64(PNG), content_type: "image/png" }])
  })

  it("emails the inbox without a Reply-To when replies are not set up, and stores the message when Resend fails", async () => {
    const tok = await token(user())
    const { env: e, mails } = supportEnv({ SUPPORT_REPLY_SECRET: undefined, SUPPORT_REPLY_DOMAIN: undefined })
    expect((await post(e, tok, msg("no reply domain yet"))).status).toBe(201)
    expect(mails).toHaveLength(1)
    expect(mails[0]!.to).toEqual(["feedback@manaflow.com"])
    expect(mails[0]).not.toHaveProperty("reply_to")
    expect(mails[0]!.text).toContain("Email replies do not reach the app yet")

    const { env: other, mails: otherMails } = supportEnv({ SUPPORT_AGENT_ADDRESS: AGENT })
    expect((await post(other, await token(user()), msg("another inbox"))).status).toBe(201)
    expect(otherMails.at(-1)!.to).toEqual([AGENT])

    const resendCalls = () => vi.mocked(globalThis.fetch).mock.calls.filter(([i]) => String(i instanceof Request ? i.url : i).startsWith("https://api.resend.com/")).length
    const before = resendCalls()
    const { env: unset } = supportEnv({ RESEND_API_KEY: undefined })
    expect((await post(unset, await token(user()), msg("no key"))).status).toBe(201)
    expect(resendCalls()).toBe(before)

    routes.unshift({ match: /^https:\/\/api\.resend\.com\/emails$/, handle: async () => new Response("down", { status: 500 }) })
    const failTok = await token(user())
    const failed = await post(e, failTok, msg("resend is down"))
    expect(failed.status).toBe(201)
    const thread = await send(e, "GET", "/v1/support/thread", { tok: failTok })
    expect(thread.json.messages.map((m: { body: string }) => m.body)).toEqual(["resend is down"])
  })

  it("refuses bodies, clientIds and attachments outside the limits", async () => {
    const tok = await token(user())
    const { env: e, mails } = supportEnv()
    const err = async (b: Record<string, unknown>) => {
      const r = await post(e, tok, b)
      return [r.status, r.json?.error]
    }
    expect(await err(msg("   "))).toEqual([400, "body_empty"])
    expect(await err({ clientId: crypto.randomUUID() })).toEqual([400, "body_empty"])
    expect(await err(msg("x".repeat(4001)))).toEqual([400, "body_too_long"])
    expect((await post(e, tok, msg("x".repeat(4000)))).status).toBe(201)
    expect(await err({ clientId: "not-a-uuid", body: "hi" })).toEqual([400, "bad_client_id"])
    expect(await err({ body: "hi" })).toEqual([400, "bad_client_id"])
    const png = { name: "a.png", mime: "image/png", dataBase64: b64(PNG) }
    expect(await err(msg("hi", { attachments: [png, png, png, png] }))).toEqual([400, "too_many_attachments"])
    expect(await err(msg("hi", { attachments: png }))).toEqual([400, "bad_attachments"])
    expect(await err(msg("hi", { attachments: [{ ...png, mime: "text/plain" }] }))).toEqual([400, "unsupported_attachment_type"])
    expect(await err(msg("hi", { attachments: [{ ...png, mime: "image/svg+xml" }] }))).toEqual([400, "unsupported_attachment_type"])
    // The bytes must be what the mime says.
    expect(await err(msg("hi", { attachments: [{ ...png, mime: "application/pdf" }] }))).toEqual([400, "unsupported_attachment_type"])
    expect(await err(msg("hi", { attachments: [{ ...png, name: "" }] }))).toEqual([400, "bad_attachment"])
    expect(await err(msg("hi", { attachments: [{ ...png, dataBase64: "!!!" }] }))).toEqual([400, "bad_attachment"])
    const big = new Uint8Array(1_572_865)
    big.set(PNG)
    expect(await err(msg("hi", { attachments: [{ ...png, dataBase64: b64ToLarge(big) }] }))).toEqual([413, "attachment_too_large"])
    const exact = new Uint8Array(1_572_864)
    exact.set(PDF)
    expect(await err(msg("three at the cap", { attachments: [0, 1, 2].map((i) => ({ name: `${i}.pdf`, mime: "application/pdf", dataBase64: b64ToLarge(exact) })) }))).toEqual([201, undefined])
    const tooBig = await send(e, "POST", "/v1/support/messages", { tok, raw: JSON.stringify(msg("x".repeat(100), { pad: "x".repeat(7 * 1024 * 1024) })) })
    expect([tooBig.status, tooBig.json.error]).toEqual([413, "payload_too_large"])
    expect(await err(["not", "an", "object"] as unknown as Record<string, unknown>)).toEqual([400, "bad_request"])
    // Only the two stored messages were emailed.
    expect(mails).toHaveLength(2)
  })

  it("rate limits posts per user with SUPPORT_LIMIT", async () => {
    const tok = await token(user())
    const keys: Array<string> = []
    const { env: e } = supportEnv({ SUPPORT_LIMIT: { limit: async ({ key }: { key: string }) => (keys.push(key), { success: keys.length <= 1 }) } })
    expect((await post(e, tok, msg("one"))).status).toBe(201)
    const r = await post(e, tok, msg("two"))
    expect(r).toMatchObject({ status: 429, json: { error: "rate_limited" } })
    expect(r.headers.get("retry-after")).toBe("60")
    expect(new Set(keys).size).toBe(1)
  })
})

/** base64 of a large array without spreading it into one call. */
function b64ToLarge(bytes: Uint8Array) {
  let s = ""
  for (let i = 0; i < bytes.length; i += 0x8000) s += String.fromCharCode(...bytes.subarray(i, i + 0x8000))
  return btoa(s)
}

describe("GET /v1/support/thread", () => {
  it("returns the messages after `after`, in order", async () => {
    const tok = await token(user())
    const { env: e } = supportEnv()
    const ids: Array<string> = []
    for (const text of ["one", "two", "three"]) ids.push((await post(e, tok, msg(text))).json.id)
    const all = await send(e, "GET", "/v1/support/thread", { tok })
    expect(all.json.messages.map((m: any) => m.body)).toEqual(["one", "two", "three"])
    const after = await send(e, "GET", `/v1/support/thread?after=${ids[0]}`, { tok })
    expect(after.json.messages.map((m: any) => m.id)).toEqual(ids.slice(1))
    expect(after.json.thread.id).toBe(all.json.thread.id)
    expect((await send(e, "GET", `/v1/support/thread?after=${ids[2]}`, { tok })).json.messages).toEqual([])
    expect(await send(e, "GET", "/v1/support/thread?after=nope", { tok })).toMatchObject({ status: 400, json: { error: "bad_after" } })
  })

  it("keeps each user's thread and attachments to that user, per build space", async () => {
    const alice = await token(user())
    const bob = await token(user())
    const { env: e } = supportEnv()
    const posted = await post(e, alice, msg("private", { attachments: [{ name: "doc.pdf", mime: "application/pdf", dataBase64: b64(PDF) }] }))
    const att = posted.json.attachments[0].id as string

    const mine = await send(e, "GET", `/v1/support/attachments/${att}`, { tok: alice })
    expect(mine.status).toBe(200)
    expect(mine.headers.get("content-type")).toBe("application/pdf")
    expect(mine.headers.get("x-content-type-options")).toBe("nosniff")
    expect([...mine.bytes!]).toEqual([...PDF])

    expect(await send(e, "GET", `/v1/support/attachments/${att}`, { tok: bob })).toMatchObject({ status: 404, json: { error: "not_found" } })
    expect((await send(e, "GET", "/v1/support/attachments/not-an-id", { tok: alice })).status).toBe(404)
    const bobs = await send(e, "GET", `/v1/support/thread?after=${posted.json.id}`, { tok: bob })
    expect(bobs.json.messages).toEqual([])
    const alices = await send(e, "GET", "/v1/support/thread", { tok: alice })
    expect(bobs.json.thread.id).not.toBe(alices.json.thread.id)

    // A dev build space is its own thread, and cannot read the stable thread's attachment.
    const dev = { "x-cmux-build-space": "dev:support-test" }
    const devThread = await send(e, "GET", "/v1/support/thread", { tok: alice, headers: dev })
    expect(devThread.json.thread.id).not.toBe(alices.json.thread.id)
    expect(devThread.json.messages).toEqual([])
    expect((await send(e, "GET", `/v1/support/attachments/${att}`, { tok: alice, headers: dev })).status).toBe(404)
  })

  it("deletes the thread with the account", async () => {
    const tok = await token(user())
    const { env: e } = supportEnv()
    await post(e, tok, msg("bye"))
    const before = (await send(e, "GET", "/v1/support/thread", { tok })).json.thread.id
    expect((await send(e, "DELETE", "/v1/me", { tok })).status).toBe(200)
    const after = await send(e, "GET", "/v1/support/thread", { tok })
    expect(after.json.thread.id).not.toBe(before)
    expect(after.json.messages).toEqual([])
  })
})

describe("email replies", () => {
  it("stores a reply from an allowed sender to a valid token, stripped, once per Message-ID, and pushes fixed text", async () => {
    const { tok, pushToken } = await phoneUser()
    const { keys, sent } = await apns()
    const { env: e } = supportEnv(keys)
    await post(e, tok, msg("help"))
    const threadId = (await send(e, "GET", "/v1/support/thread", { tok })).json.thread.id as string
    const to = await replyAddress(SECRET, DOMAIN, threadId)

    const raw = appleReply(to, "Thanks, that is fixed in the next build=E2=80=94try it tomorrow.", "<reply-1@example.test>")
    expect(await receive(e, inbound(to.toUpperCase(), `Agent <${AGENT}>`, raw))).toBeUndefined()
    // A redelivery of the same email is not stored twice.
    expect(await receive(e, inbound(to, AGENT, raw))).toBeUndefined()

    const thread = await send(e, "GET", "/v1/support/thread", { tok })
    expect(thread.json.messages.map((m: any) => [m.role, m.body])).toEqual([
      ["user", "help"],
      ["support", "Thanks, that is fixed in the next build\u2014try it tomorrow."]
    ])
    expect(thread.json.messages[1]).toMatchObject({ clientId: expect.stringMatching(/^email-[0-9a-f]{32}$/), attachments: [] })

    expect(sent).toHaveLength(1)
    expect(sent[0]!.token).toBe(pushToken)
    expect(sent[0]!.body).toEqual({
      aps: { alert: { title: SUPPORT_REPLY_TITLE, body: SUPPORT_REPLY_BODY }, sound: "default", "thread-id": "cmux-support", category: "CMUX_SUPPORT_REPLY" },
      cmuxSupport: { kind: SUPPORT_REPLY_KIND, threadId, messageId: thread.json.messages[1].id }
    })
    expect(SUPPORT_REPLY_TITLE).toBe("cmux Support")
    expect(SUPPORT_REPLY_BODY).toBe("You have a new reply")
    // The reply text never reaches APNs.
    expect(JSON.stringify(sent[0]!.body)).not.toContain("fixed")
    expect(sent[0]!.headers.get("apns-collapse-id")).toBe(`support-${threadId.replace(/-/g, "")}`)
  })

  it("rejects a bad token, another domain, a sender not on the list, an empty reply and an unknown thread", async () => {
    const tok = await token(user())
    const { env: e } = supportEnv()
    await post(e, tok, msg("help"))
    const threadId = (await send(e, "GET", "/v1/support/thread", { tok })).json.thread.id as string
    const to = await replyAddress(SECRET, DOMAIN, threadId)
    const forged = to.replace(/-([a-z2-7])/, (_, c: string) => `-${c === "a" ? "b" : "a"}`)
    expect(await receive(e, inbound(forged, AGENT, appleReply(forged, "hi")))).toBe("unknown recipient")
    const otherSecret = await replyAddress("another-secret", DOMAIN, threadId)
    expect(await receive(e, inbound(otherSecret, AGENT, appleReply(otherSecret, "hi")))).toBe("unknown recipient")
    const otherDomain = to.replace(DOMAIN, "elsewhere.test")
    expect(await receive(e, inbound(otherDomain, AGENT, appleReply(otherDomain, "hi")))).toBe("unknown recipient")
    expect(await receive(e, inbound(`support@${DOMAIN}`, AGENT, appleReply(to, "hi")))).toBe("unknown recipient")
    expect(await receive(e, inbound(to, "mallory@example.test", appleReply(to, "hi")))).toBe("sender not allowed")
    expect(await receive(e, inbound(to, AGENT, appleReply(to, "")))).toBe("empty reply")
    const ghost = await replyAddress(SECRET, DOMAIN, crypto.randomUUID())
    expect(await receive(e, inbound(ghost, AGENT, appleReply(ghost, "hi")))).toBe("unknown thread")
    expect(await receive({ ...e, SUPPORT_REPLY_SECRET: undefined }, inbound(to, AGENT, appleReply(to, "hi")))).toBe("support replies are not configured")
    expect((await send(e, "GET", "/v1/support/thread", { tok })).json.messages.map((m: any) => m.role)).toEqual(["user"])
  })
})

describe("quote and signature stripping", () => {
  it("cuts Apple Mail and iOS replies at the attribution and the signature", () => {
    expect(stripReply("Fixed now.\n\nSent from my iPhone\n\n> On Dec 19, 2026, at 10:00, cmux Support <a@b> wrote:\n> old")).toBe("Fixed now.")
    expect(stripReply("Fixed now.\n\nOn Dec 19, 2026, at 10:00 AM, cmux Support <support+x@b.test> wrote:\n\n> old\n> older")).toBe("Fixed now.")
  })

  it("cuts Gmail's wrapped attribution and keeps a line that only starts with On", () => {
    const text = "Hi Alice,\n\nOn Monday we ship the fix.\n\nOn Fri, Dec 19, 2026 at 10:00 AM cmux Support <\nsupport+abc@reply.example.test> wrote:\n\n> hello\n>\n"
    expect(stripReply(text)).toBe("Hi Alice,\n\nOn Monday we ship the fix.")
  })

  it("cuts Outlook headers, signature delimiters and stray quoted lines", () => {
    expect(stripReply("Yes.\r\n\r\n-----Original Message-----\r\nFrom: x\r\nSent: y\r\n")).toBe("Yes.")
    expect(stripReply("Yes.\n\nFrom: cmux Support <a@b>\nSent: Friday\nTo: me\n\nold")).toBe("Yes.")
    expect(stripReply("Yes.\n-- \nThe Agent\ncmux")).toBe("Yes.")
    expect(stripReply("Get Outlook for iOS")).toBe("")
    expect(stripReply("> quoted only\n> more")).toBe("")
    expect(stripReply("first\n> inline quote\nsecond")).toBe("first\nsecond")
  })

  it("reads the text part of a multipart Gmail reply, and the HTML when there is no text part", () => {
    const raw = [
      "From: a@b",
      'Content-Type: multipart/alternative; boundary="000000000000abc"',
      "",
      "--000000000000abc",
      'Content-Type: text/plain; charset="UTF-8"',
      "Content-Transfer-Encoding: base64",
      "",
      b64(new TextEncoder().encode("Try restarting the Mac app. \u00e9")),
      "",
      "--000000000000abc",
      'Content-Type: text/html; charset="UTF-8"',
      "",
      "<div>ignored</div>",
      "--000000000000abc--",
      ""
    ].join("\r\n")
    expect(stripReply(messageText(new TextEncoder().encode(raw)))).toBe("Try restarting the Mac app. \u00e9")
    const html = [
      "Content-Type: multipart/mixed; boundary=outer",
      "",
      "--outer",
      "Content-Type: text/html; charset=utf-8",
      "",
      '<div dir="ltr">Works &amp; ships<br>tomorrow</div><div class="gmail_quote">On Fri ... wrote:<blockquote>old</blockquote></div>',
      "--outer",
      "Content-Type: text/plain",
      "Content-Disposition: attachment; filename=log.txt",
      "",
      "not the reply",
      "--outer--"
    ].join("\n")
    expect(stripReply(messageText(new TextEncoder().encode(html)))).toBe("Works & ships\ntomorrow")
    expect(htmlText('<p>Hi</p><blockquote type="cite">old</blockquote>').trim()).toBe("Hi")
  })
})

describe("POST /v1/support/agent/replies (bridge)", () => {
  it("needs the bridge secret", async () => {
    const { env: e } = supportEnv()
    const body = { threadId: crypto.randomUUID(), body: "hi", clientId: "imsg-1" }
    expect(await send(e, "POST", "/v1/support/agent/replies", { body })).toMatchObject({ status: 401, json: { error: "unauthorized" } })
    expect((await send(e, "POST", "/v1/support/agent/replies", { body, headers: { authorization: "Bearer wrong" } })).status).toBe(401)
    // A Stack token is not the bridge secret.
    expect((await send(e, "POST", "/v1/support/agent/replies", { body, tok: await token(user()) })).status).toBe(401)
    expect((await send({ ...e, SUPPORT_BRIDGE_SECRET: undefined }, "POST", "/v1/support/agent/replies", { body, headers: { authorization: "Bearer " } })).status).toBe(401)
    expect((await send({ ...e, SUPPORT_BRIDGE_SECRET: undefined }, "POST", "/v1/support/agent/replies", { body, headers: { authorization: `Bearer ${BRIDGE}` } })).status).toBe(401)
  })

  it("stores the reply once per clientId and pushes it with the fixed text", async () => {
    const { tok, pushToken } = await phoneUser()
    const { keys, sent } = await apns()
    const { env: e } = supportEnv(keys)
    await post(e, tok, msg("help"))
    const threadId = (await send(e, "GET", "/v1/support/thread", { tok })).json.thread.id as string
    const auth = { authorization: `Bearer ${BRIDGE}` }
    const body = { threadId, body: "  On it, give me a minute.  ", clientId: "imsg-42" }
    const first = await send(e, "POST", "/v1/support/agent/replies", { body, headers: auth })
    expect(first).toMatchObject({ status: 201, json: { role: "support", body: "On it, give me a minute.", clientId: "imsg-42", attachments: [] } })
    expect(await send(e, "POST", "/v1/support/agent/replies", { body, headers: auth })).toMatchObject({ status: 200, json: { id: first.json.id } })
    expect(sent).toHaveLength(1)
    expect(sent[0]).toMatchObject({ token: pushToken, body: { aps: { alert: { title: "cmux Support", body: "You have a new reply" } }, cmuxSupport: { kind: "support_reply", threadId, messageId: first.json.id } } })
    const thread = await send(e, "GET", "/v1/support/thread", { tok })
    expect(thread.json.messages.map((m: any) => m.role)).toEqual(["user", "support"])

    expect(await send(e, "POST", "/v1/support/agent/replies", { body: { ...body, threadId: crypto.randomUUID() }, headers: auth })).toMatchObject({ status: 404, json: { error: "thread_not_found" } })
    expect(await send(e, "POST", "/v1/support/agent/replies", { body: { ...body, clientId: "has space" }, headers: auth })).toMatchObject({ status: 400, json: { error: "bad_client_id" } })
    expect(await send(e, "POST", "/v1/support/agent/replies", { body: { ...body, body: " " }, headers: auth })).toMatchObject({ status: 400, json: { error: "body_empty" } })
  })
})
