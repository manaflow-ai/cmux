/**
 * Support chat storage (PROTOCOL.md "Support chat"): one thread per owner key and build space, its messages in
 * order (`seq`), and the user's attachments as bytes in the database (the Worker binds no blob store; a prototype
 * keeps them next to their message, at most 3 x 1.5 MB per message).
 *
 * Two implementations: memory (tests, `wrangler dev` of the local config) and MySQL (cmux-next-vitess through
 * Hyperdrive, tables `mobile_support_*`). The Postgres twin of the tables is in src/schema.ts and drizzle/0007.
 */
import { Buffer } from "node:buffer"
import type { MysqlConn } from "./store-mysql.ts"

export type SupportRole = "user" | "support"
export type SupportStatus = "open" | "closed"

export interface SupportThread {
  id: string
  /** The owner key (src/index.ts ownerKey). */
  ownerUserId: string
  /** The build space ("" stable, `dev:<slug>`). */
  space: string
  status: SupportStatus
  createdAt: string
}

export interface SupportAttachmentMeta {
  id: string
  name: string
  mime: string
  size: number
}

export interface SupportMessage {
  id: string
  threadId: string
  /** Order within the thread, from 1. Never on the wire: `after` names a message id. */
  seq: number
  clientId: string | null
  role: SupportRole
  body: string
  attachments: Array<SupportAttachmentMeta>
  createdAt: string
}

export interface NewSupportAttachment {
  name: string
  mime: string
  bytes: Uint8Array
}

export interface NewSupportMessage {
  /** The idempotency key: a second add with the same one in the thread returns the first message. */
  clientId: string | null
  role: SupportRole
  body: string
  attachments: ReadonlyArray<NewSupportAttachment>
}

/** The most messages one read returns. */
export const SUPPORT_PAGE = 200

export interface SupportStore {
  /** The owner's thread in `space`, created on first use. */
  thread(space: string, ownerUserId: string): Promise<SupportThread>
  /** A thread by id in any space (an inbound reply or the bridge names it). */
  threadById(id: string): Promise<SupportThread | undefined>
  /**
   * The thread's messages in order. With `afterId` (a message of this thread), the ones after it, at most
   * SUPPORT_PAGE; without it, or when it names no message of this thread, the newest SUPPORT_PAGE.
   */
  messages(threadId: string, afterId?: string): Promise<Array<SupportMessage>>
  /** Adds a message; `created` is false when its clientId was already in the thread (the stored message comes back). */
  addMessage(threadId: string, m: NewSupportMessage): Promise<{ message: SupportMessage; created: boolean }>
  /** An attachment's bytes, only when its thread is the owner's in `space`. */
  attachment(space: string, ownerUserId: string, id: string): Promise<{ meta: SupportAttachmentMeta; bytes: Uint8Array } | undefined>
  /** Deletes the owner's threads, messages and attachments in one space or every space. */
  deleteOwner(ownerUserId: string, scope: { space: string } | "all"): Promise<number>
  close(): Promise<void>
}

// MARK: Memory

const mem = {
  threads: new Map<string, SupportThread>(),
  messages: new Map<string, Array<SupportMessage>>(),
  blobs: new Map<string, { threadId: string; meta: SupportAttachmentMeta; bytes: Uint8Array }>()
}
const copyMessage = (m: SupportMessage): SupportMessage => ({ ...m, attachments: m.attachments.map((a) => ({ ...a })) })

/** Newest SUPPORT_PAGE, or the SUPPORT_PAGE after `afterSeq`, in order. */
const page = <T extends { seq: number }>(all: ReadonlyArray<T>, afterSeq: number | undefined): Array<T> =>
  afterSeq === undefined ? all.slice(-SUPPORT_PAGE) : all.filter((m) => m.seq > afterSeq).slice(0, SUPPORT_PAGE)

export const memorySupportStore = (): SupportStore => ({
  async thread(space, ownerUserId) {
    for (const t of mem.threads.values()) if (t.space === space && t.ownerUserId === ownerUserId) return { ...t }
    const t: SupportThread = { id: crypto.randomUUID(), ownerUserId, space, status: "open", createdAt: new Date().toISOString() }
    mem.threads.set(t.id, t)
    mem.messages.set(t.id, [])
    return { ...t }
  },
  async threadById(id) {
    const t = mem.threads.get(id.toLowerCase())
    return t ? { ...t } : undefined
  },
  async messages(threadId, afterId) {
    const all = mem.messages.get(threadId) ?? []
    const after = afterId === undefined ? undefined : all.find((m) => m.id === afterId.toLowerCase())?.seq
    return page(all, after).map(copyMessage)
  },
  async addMessage(threadId, m) {
    const all = mem.messages.get(threadId)
    if (!all) throw new Error("no such support thread")
    const dup = m.clientId === null ? undefined : all.find((x) => x.clientId === m.clientId)
    if (dup) return { message: copyMessage(dup), created: false }
    const id = crypto.randomUUID()
    const attachments = m.attachments.map((a) => ({ id: crypto.randomUUID(), name: a.name, mime: a.mime, size: a.bytes.byteLength }))
    m.attachments.forEach((a, i) => mem.blobs.set(attachments[i]!.id, { threadId, meta: attachments[i]!, bytes: a.bytes.slice() }))
    const message: SupportMessage = {
      id,
      threadId,
      seq: (all.at(-1)?.seq ?? 0) + 1,
      clientId: m.clientId,
      role: m.role,
      body: m.body,
      attachments,
      createdAt: new Date().toISOString()
    }
    all.push(message)
    return { message: copyMessage(message), created: true }
  },
  async attachment(space, ownerUserId, id) {
    const b = mem.blobs.get(id.toLowerCase())
    const t = b && mem.threads.get(b.threadId)
    if (!b || !t || t.space !== space || t.ownerUserId !== ownerUserId) return undefined
    return { meta: { ...b.meta }, bytes: b.bytes.slice() }
  },
  async deleteOwner(ownerUserId, scope) {
    let n = 0
    for (const t of [...mem.threads.values()]) {
      if (t.ownerUserId !== ownerUserId || (scope !== "all" && t.space !== scope.space)) continue
      mem.threads.delete(t.id)
      mem.messages.delete(t.id)
      for (const [k, b] of mem.blobs) if (b.threadId === t.id) mem.blobs.delete(k)
      n++
    }
    return n
  },
  close: async () => {}
})

// MARK: MySQL

type ThreadRow = { id: string; owner_user_id: string; space: string; status: string; created_at: string }
type MessageRow = { id: string; thread_id: string; seq: number; client_id: string | null; role: string; body: string; created_at: string }
type AttachmentRow = { id: string; message_id: string; name: string; mime: string; size: number }

/** "2026-10-28 06:41:36.122" (UTC, dateStrings) to ISO 8601. */
const iso = (s: string): string => `${s.replace(" ", "T")}${s.includes(".") ? "" : ".000"}Z`
/** ISO 8601 to MySQL datetime(3). */
const sqlTime = (d: Date): string => d.toISOString().replace("T", " ").replace("Z", "")
const DUPLICATE = 1062
const marks = (n: number) => Array.from({ length: n }, () => "?").join(", ")

const threadOf = (r: ThreadRow): SupportThread => ({
  id: r.id,
  ownerUserId: r.owner_user_id,
  space: r.space,
  status: r.status === "closed" ? "closed" : "open",
  createdAt: iso(r.created_at)
})

/**
 * The support store on cmux-next-vitess. The tables come from backend/db/drizzle-mysql/0007_mobile_support_chat.sql;
 * until it is applied every support route fails, which is why
 * SUPPORT_CHAT_ENABLED stays off where it was not.
 */
export const mysqlSupportStore = async (conn: MysqlConn): Promise<SupportStore> => {
  await conn.query("SET time_zone = '+00:00'")
  const rows = async <T>(sql: string, values: Array<unknown> = []): Promise<Array<T>> => (await conn.query(sql, values))[0] as Array<T>
  const withAttachments = async (ms: Array<MessageRow>): Promise<Array<SupportMessage>> => {
    const ids = ms.map((m) => m.id)
    const atts = ids.length
      ? await rows<AttachmentRow>(`SELECT id, message_id, name, mime, size FROM mobile_support_attachments WHERE message_id IN (${marks(ids.length)}) ORDER BY idx`, ids)
      : []
    return ms.map((m) => ({
      id: m.id,
      threadId: m.thread_id,
      seq: Number(m.seq),
      clientId: m.client_id,
      role: m.role === "support" ? "support" : "user",
      body: m.body,
      attachments: atts.filter((a) => a.message_id === m.id).map((a) => ({ id: a.id, name: a.name, mime: a.mime, size: Number(a.size) })),
      createdAt: iso(m.created_at)
    }))
  }
  const byClient = async (threadId: string, clientId: string) =>
    (await withAttachments(await rows<MessageRow>("SELECT * FROM mobile_support_messages WHERE thread_id = ? AND client_id = ? LIMIT 1", [threadId, clientId])))[0]
  return {
    async thread(space, ownerUserId) {
      const find = async () => (await rows<ThreadRow>("SELECT * FROM mobile_support_threads WHERE owner_user_id = ? AND space = ? LIMIT 1", [ownerUserId, space])).map(threadOf)[0]
      const found = await find()
      if (found) return found
      // The (owner_user_id, space) unique key keeps one thread when two first reads race.
      await conn.query("INSERT IGNORE INTO mobile_support_threads (id, owner_user_id, space, status, created_at) VALUES (?, ?, ?, 'open', ?)", [
        crypto.randomUUID(),
        ownerUserId,
        space,
        sqlTime(new Date())
      ])
      const made = await find()
      if (!made) throw new Error("support thread was not created")
      return made
    },
    async threadById(id) {
      return (await rows<ThreadRow>("SELECT * FROM mobile_support_threads WHERE id = ? LIMIT 1", [id.toLowerCase()])).map(threadOf)[0]
    },
    async messages(threadId, afterId) {
      const [after] = afterId === undefined ? [] : await rows<{ seq: number }>("SELECT seq FROM mobile_support_messages WHERE thread_id = ? AND id = ? LIMIT 1", [threadId, afterId.toLowerCase()])
      const ms = after
        ? await rows<MessageRow>("SELECT * FROM mobile_support_messages WHERE thread_id = ? AND seq > ? ORDER BY seq LIMIT ?", [threadId, Number(after.seq), SUPPORT_PAGE])
        : (await rows<MessageRow>("SELECT * FROM mobile_support_messages WHERE thread_id = ? ORDER BY seq DESC LIMIT ?", [threadId, SUPPORT_PAGE])).reverse()
      return withAttachments(ms)
    },
    async addMessage(threadId, m) {
      if (m.clientId !== null) {
        const dup = await byClient(threadId, m.clientId)
        if (dup) return { message: dup, created: false }
      }
      // seq is the thread's next; the (thread_id, seq) unique key turns a race into a retry.
      for (let attempt = 0; attempt < 5; attempt++) {
        const id = crypto.randomUUID()
        const now = sqlTime(new Date())
        await conn.query("START TRANSACTION")
        try {
          const [{ next }] = (await rows<{ next: number }>("SELECT COALESCE(MAX(seq), 0) + 1 AS next FROM mobile_support_messages WHERE thread_id = ?", [threadId])) as [{ next: number }]
          await conn.query("INSERT INTO mobile_support_messages (id, thread_id, seq, client_id, role, body, created_at) VALUES (?, ?, ?, ?, ?, ?, ?)", [
            id,
            threadId,
            Number(next),
            m.clientId,
            m.role,
            m.body,
            now
          ])
          for (const [i, a] of m.attachments.entries())
            await conn.query("INSERT INTO mobile_support_attachments (id, message_id, thread_id, idx, name, mime, size, data, created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)", [
              crypto.randomUUID(),
              id,
              threadId,
              i,
              a.name,
              a.mime,
              a.bytes.byteLength,
              // mysql2 escapes a Buffer as binary; a plain Uint8Array would be read as a list of numbers.
              Buffer.from(a.bytes.buffer, a.bytes.byteOffset, a.bytes.byteLength),
              now
            ])
          await conn.query("COMMIT")
        } catch (e) {
          await conn.query("ROLLBACK").catch(() => {})
          if ((e as { errno?: unknown }).errno !== DUPLICATE) throw e
          // The same clientId committed first: that message is the answer.
          if (m.clientId !== null) {
            const dup = await byClient(threadId, m.clientId)
            if (dup) return { message: dup, created: false }
          }
          continue
        }
        const [message] = await withAttachments(await rows<MessageRow>("SELECT * FROM mobile_support_messages WHERE id = ?", [id]))
        if (!message) throw new Error("support message was not stored")
        return { message, created: true }
      }
      throw new Error("support message seq kept colliding")
    },
    async attachment(space, ownerUserId, id) {
      const [r] = await rows<AttachmentRow & { data: Uint8Array }>(
        `SELECT a.id, a.message_id, a.name, a.mime, a.size, a.data FROM mobile_support_attachments a
         JOIN mobile_support_threads t ON t.id = a.thread_id WHERE a.id = ? AND t.owner_user_id = ? AND t.space = ? LIMIT 1`,
        [id.toLowerCase(), ownerUserId, space]
      )
      if (!r) return undefined
      return { meta: { id: r.id, name: r.name, mime: r.mime, size: Number(r.size) }, bytes: new Uint8Array(r.data) }
    },
    async deleteOwner(ownerUserId, scope) {
      const threads =
        scope === "all"
          ? await rows<{ id: string }>("SELECT id FROM mobile_support_threads WHERE owner_user_id = ?", [ownerUserId])
          : await rows<{ id: string }>("SELECT id FROM mobile_support_threads WHERE owner_user_id = ? AND space = ?", [ownerUserId, scope.space])
      const ids = threads.map((t) => t.id)
      if (!ids.length) return 0
      await conn.query(`DELETE FROM mobile_support_attachments WHERE thread_id IN (${marks(ids.length)})`, ids)
      await conn.query(`DELETE FROM mobile_support_messages WHERE thread_id IN (${marks(ids.length)})`, ids)
      await conn.query(`DELETE FROM mobile_support_threads WHERE id IN (${marks(ids.length)})`, ids)
      return ids.length
    },
    close: () => conn.end()
  }
}
