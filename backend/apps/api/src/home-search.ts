import { isDevSpace, spaceOfEnv, spacedName, unspacedName } from "./build-space.ts"
import { conversation as homeConversation } from "@cmux/home-core"
import type { Principal } from "@cmux/ownership"
import { readResendingOnLostConnection } from "./lost-connection.ts"
import { projectionReadMode, shadowRead } from "./projection-reads.ts"
import type { Env } from "./env.ts"
import { foldedMatch, isDroppedMark } from "./home-search-fold.ts"

/**
 * `home.search` (home-messaging.md sections 7 and 20): the PlanetScale projection through the
 * read-only Hyperdrive (role search-ro). Permission is membership: a hit needs a current
 * participant row for the caller, and `since_join` is honored through `visible_from_seq`.
 * Retracted messages are deleted from the projection, so they never match. Matching is a
 * case-insensitive substring (pg_trgm index); results are newest first; the snippet is 120
 * code points centered on the match (home-core snippetOf), the same hit shape as the local
 * `conversation-search`.
 */

export interface SearchParams {
  readonly q: string
  readonly conversation?: string
  readonly author?: string
  readonly kind?: string
  readonly before?: string
  readonly cursor?: string
  readonly limit?: number
}

export interface SearchHit {
  readonly conversation: string
  readonly title: string | null
  readonly seq: number
  readonly message_id: string
  readonly author: string
  readonly created_at: string
  readonly snippet: string
  readonly ranges: ReadonlyArray<{ start: number; length: number }>
}

/** home-core search.ts MAX_QUERY_CHARS (the catalog caps q at 200 too). */
const MAX_QUERY_CHARS = 200
export const likeEscape = (s: string) => s.replace(/[\\%_]/g, (c) => `\\${c}`)

/** Opaque cursor: the last hit's (created_at, conversation, seq). */
export const encodeCursor = (h: SearchHit) => Buffer.from(JSON.stringify([h.created_at, h.conversation, h.seq])).toString("base64url")
const decodeCursor = (c: string): [string, string, number] | null => {
  try {
    const v = JSON.parse(Buffer.from(c, "base64url").toString("utf8")) as unknown
    return Array.isArray(v) && v.length === 3 && typeof v[0] === "string" && !Number.isNaN(Date.parse(v[0])) && typeof v[1] === "string" && v[1].length <= 64 && Number.isSafeInteger(v[2])
      ? (v as [string, string, number])
      : null
  } catch {
    return null
  }
}

/** Code-point index of the first case-insensitive match of `needle` in `chars`, or -1. */
const findMatch = (chars: ReadonlyArray<string>, needle: ReadonlyArray<string>) => {
  const lower = chars.map((c) => c.toLowerCase())
  for (let i = 0; i + needle.length <= lower.length; i++) if (needle.every((c, k) => lower[i + k] === c)) return i
  return -1
}

/**
 * The hit for one row: snippet (120 code points around the match) and the match range inside it.
 * The plain case-insensitive match comes first (what Postgres ILIKE matched, and the cheap path);
 * only when it finds nothing does the match fold accents as the MySQL collation does
 * (home-search-fold.ts), so a row that matched only through folding still gets its range.
 */
export const hitOf = (row: { conversation_id: string; title: string | null; seq: string | number; message_id: string; author_id: string; created_at: Date | string; body: string }, q: string): SearchHit => {
  const needle = [...q.toLowerCase()]
  const chars = [...row.body]
  const at = findMatch(chars, needle)
  // A plain match ending before accents the fold drops (`cafe` in a decomposed `café`) covers them too.
  let end = at + needle.length
  while (at >= 0 && end < chars.length && isDroppedMark(chars[end]!)) end++
  const match = at >= 0 ? { start: at, length: end - at } : foldedMatch(row.body, q)
  const { snippet, from, to, lead } = homeConversation.snippetWindow(row.body, match?.start ?? 0, match?.length ?? needle.length)
  // The part of the match the snippet shows, in snippet offsets.
  const shownStart = match ? Math.max(match.start, from) : 0
  const shownEnd = match ? Math.min(match.start + match.length, to) : 0
  return {
    conversation: row.conversation_id,
    title: row.title,
    seq: Number(row.seq),
    message_id: row.message_id,
    author: row.author_id,
    created_at: new Date(row.created_at).toISOString(),
    snippet,
    ranges: shownEnd > shownStart ? [{ start: shownStart - from + lead, length: shownEnd - shownStart }] : []
  }
}

export type SearchResult = { ok: true; value: { hits: Array<SearchHit>; cursor?: string } } | { ok: false; code: string; message: string }
export type PreparedSearch = { readonly me: string; readonly q: string; readonly limit: number; readonly cursor: [string, string, number] | undefined }

/** Validation shared by both projection dialects: the caller, the query, the limit and the cursor. */
export const prepareSearch = (principal: Principal, params: SearchParams): PreparedSearch | { ok: false; code: string; message: string } => {
  const me = homeConversation.actorOf(principal)
  if (!me || principal.agent) return { ok: false, code: "auth.forbidden", message: "search is for human participants" }
  const q = typeof params.q === "string" ? params.q : ""
  if ([...q].length < 1 || [...q].length > MAX_QUERY_CHARS) return { ok: false, code: "validation.invalid", message: "invalid_query" }
  const limit = params.limit === undefined ? 20 : params.limit
  if (!Number.isInteger(limit) || limit < 1 || limit > 100) return { ok: false, code: "validation.invalid", message: "invalid_limit" }
  const cursor = params.cursor ? decodeCursor(params.cursor) : undefined
  if (params.cursor && !cursor) return { ok: false, code: "validation.invalid", message: "invalid cursor" }
  if (params.before !== undefined && (typeof params.before !== "string" || Number.isNaN(Date.parse(params.before)))) return { ok: false, code: "validation.invalid", message: "invalid before" }
  // An install's grant must cover reads (sessions are the user).
  if (principal.kind !== "session" && !(principal.grant_classes ?? []).includes("read")) return { ok: false, code: "auth.forbidden", message: "grant does not cover read" }
  return { me, q, limit, cursor: cursor ?? undefined }
}

/** The ordered keys of an answer for the shadow-read compare (ids and seqs, never text). */
const searchKeys = (r: SearchResult): Array<string> =>
  r.ok ? [...r.value.hits.map((h) => `${h.conversation}/${h.seq}`), `cursor:${r.value.cursor ?? ""}`] : [`error:${r.code}`]

export const homeSearch = async (env: Env, principal: Principal, params: SearchParams): Promise<SearchResult> => {
  // MySQL reads after the verified cutover (vitess-migration-DESIGN.md); shadow compares both first.
  // A dev build's rows are in Postgres only (build-space-projection.ts).
  const mode = isDevSpace(env.BUILD_SPACE) ? "postgres" : projectionReadMode(env)
  const mysql = async () => (await import("./home-search-mysql.ts")).homeSearchMysql(env, principal, params)
  if (mode === "mysql") return mysql()
  if (mode === "shadow") return shadowRead("home.search", () => homeSearchPostgres(env, principal, params), mysql, searchKeys)
  return homeSearchPostgres(env, principal, params)
}

const homeSearchPostgres = async (env: Env, principal: Principal, params: SearchParams): Promise<SearchResult> => {
  const prepared = prepareSearch(principal, params)
  if ("ok" in prepared) return prepared
  const { me, q, limit, cursor } = prepared
  if (!env.HYPERDRIVE_RO) return { ok: false, code: "home.not_configured", message: "search is not configured on this deployment" }
  const where = [
    "p.participant_id = $1",
    "p.left_at IS NULL",
    "p.kind = 'human'",
    "s.seq > p.visible_from_seq",
    "s.body ILIKE $2 ESCAPE '\\'",
    // Only this build's conversations (build-space.ts): nightly and stable rows have space ''.
    "p.space = $3"
  ]
  const space = spaceOfEnv(env)
  const args: Array<unknown> = [me, `%${likeEscape(q)}%`, space]
  const add = (sql: string, value: unknown) => {
    args.push(value)
    where.push(sql.replace("?", `$${args.length}`))
  }
  if (params.conversation) add("p.conversation_id = ?", spacedName(space, params.conversation))
  if (params.author) add("s.author_id = ?", params.author)
  if (params.kind) add("c.kind = ?", params.kind)
  if (params.before) add("s.created_at < ?", params.before)
  if (cursor) {
    args.push(cursor[0], cursor[1], cursor[2])
    const n = args.length
    where.push(`(s.created_at, s.conversation_id, s.seq) < ($${n - 2}::timestamptz, $${n - 1}, $${n})`)
  }
  args.push(limit)
  const sql = `SELECT s.conversation_id, c.title, s.seq, s.message_id, s.author_id, s.created_at, s.body
    FROM home_participants p
    JOIN home_message_search s ON s.conversation_id = p.conversation_id
    JOIN home_conversations c ON c.id = p.conversation_id
    WHERE ${where.join(" AND ")}
    ORDER BY s.created_at DESC, s.conversation_id DESC, s.seq DESC
    LIMIT $${args.length}`

  // Loaded on first search only (as in projection.ts): pg is CommonJS with node:net.
  const { default: pg } = await import("pg")
  // Bounded: a short query cannot use the trigram index, so the server stops it after 3 s.
<<<<<<< ours
  const connectionString = env.HYPERDRIVE_RO.connectionString
  // Each attempt opens its own client, so a resend after a lost connection never reuses the dead one.
  const read = async () => {
    const client = new pg.Client({ connectionString, statement_timeout: 3000, query_timeout: 4000, connectionTimeoutMillis: 5000 })
    try {
      await client.connect()
      return await client.query(sql, args)
    } finally {
      await client.end().catch(() => {})
    }
=======
  const client = new pg.Client({ connectionString: env.HYPERDRIVE_RO.connectionString, statement_timeout: 3000, query_timeout: 4000, connectionTimeoutMillis: 5000 })
  try {
    const connected = await client.connect().then(() => true, () => false)
    const res = connected ? await client.query(sql, args).catch(() => null) : null
    if (!res) return { ok: false, code: "search.unavailable", message: "search failed or timed out; try a longer query" }
    // A dev build's projected ids carry its space (build-space-projection.ts); its clients see their own ids.
    const hits = res.rows.map((r) => hitOf({ ...r, conversation_id: unspacedName(space, r.conversation_id) }, q))
    return { ok: true, value: { hits, ...(hits.length === limit ? { cursor: encodeCursor(hits[hits.length - 1]!) } : {}) } }
  } finally {
    await client.end().catch(() => {})
>>>>>>> theirs
  }
  const res = await readResendingOnLostConnection(read).catch(() => null)
  if (!res) return { ok: false, code: "search.unavailable", message: "search failed or timed out; try a longer query" }
  // A dev build's projected ids carry its space (build-space-projection.ts); its clients see their own ids.
  const hits = res.rows.map((r) => hitOf({ ...r, conversation_id: unspacedName(space, r.conversation_id) }, q))
  return { ok: true, value: { hits, ...(hits.length === limit ? { cursor: encodeCursor(hits[hits.length - 1]!) } : {}) } }
}
