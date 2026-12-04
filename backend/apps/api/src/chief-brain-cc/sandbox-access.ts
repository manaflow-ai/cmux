import type { ChiefBrainDO } from "../chief-brain/brain-do.ts"
import { writeConfig } from "../chief-brain/brain-store.ts"
import { CcError } from "./vm.ts"
import { providerCall } from "../machine-providers.ts"

/**
 * Client sessions for the Chief's sandboxes (Lawrence, 2026-10-21): one provider identity per Chief, a VM grant
 * only for the sandboxes it made, with the Linux users set explicitly, and a short-lived access token minted,
 * stored and rotated here. exec runs with that token, so it reaches only that VM as those users; the team key never
 * reaches a VM, the turn machine, the Chief or the Mac. The grant is revoked when the sandbox is deleted, and the
 * identity (its tokens and grants with it) when the Chief is archived. Tokens are never logged or returned. The
 * provider calls run on the platform (cmux-platform src/server/apiProviders/chiefVm/access.ts); this file keeps the
 * state and decides when to grant, rotate and revoke.
 */
export const LINUX_USERS = ["root", "chief"] as const
const TOKEN_TTL_MS = 15 * 60_000
const ROTATE_BEFORE_MS = 3 * 60_000

type Access = { identity: string; token?: string; token_id?: string; expires_at?: number; granted: Array<string> }
const KEY = "cc_identity"

const read = (b: ChiefBrainDO): Access | null => {
  const raw = b.sql.exec<{ value: string }>(`SELECT value FROM cb_config WHERE name = ?`, KEY).toArray()[0]?.value
  try {
    const a = JSON.parse(raw ?? "null") as Access | null
    return a && typeof a.identity === "string" ? { ...a, granted: Array.isArray(a.granted) ? a.granted : [] } : null
  } catch {
    return null
  }
}
const write = (b: ChiefBrainDO, a: Access | null) => (a ? writeConfig(b.sql, { [KEY]: JSON.stringify(a) }) : void b.sql.exec(`DELETE FROM cb_config WHERE name = ?`, KEY))
/** One client-session call on the platform; a failure comes back as a CcError with the platform's message. */
const access = async <T>(b: ChiefBrainDO, method: string, ...args: Array<unknown>): Promise<T> => {
  try {
    return (await providerCall(b.doEnv, { kind: "chiefVm", method: method as never, args })) as T
  } catch (e) {
    throw new CcError(e instanceof Error ? e.message : `${method}: failed`)
  }
}

/** This Chief's identity, made on first use (one creation at a time, so two first calls share one identity). */
const making = new WeakMap<object, Promise<Access>>()
const identity = async (b: ChiefBrainDO): Promise<Access> => {
  const have = read(b)
  if (have) return have
  const busy = making.get(b.sql)
  if (busy) return busy
  const p = (async () => {
    const made = await access<{ status: number; id: string | null }>(b, "identity.create")
    if (!made.id) throw new CcError(`identity: ${made.status}`)
    const a: Access = { identity: made.id, granted: [] }
    write(b, a)
    return a
  })().finally(() => making.delete(b.sql))
  making.set(b.sql, p)
  return p
}

/** Grants this Chief's identity VM `vm` as LINUX_USERS (once per VM). */
export const grant = async (b: ChiefBrainDO, vm: string, retried = false): Promise<void> => {
  const a = await identity(b)
  if (a.granted.includes(vm)) return
  const status = await access<number>(b, "grant.add", a.identity, vm, [...LINUX_USERS])
  // 404 on the grant: when the identity itself is gone at the provider (deleted outside the Worker), forget it and
  // grant once on a new one; a missing VM leaves the identity alone.
  if (status === 404 && !retried) {
    const who = await access<number | null>(b, "identity.get", a.identity).catch(() => null)
    if (who === 404) return write(b, null), grant(b, vm, true)
  }
  // 409: granted already (an earlier call whose answer was lost).
  if ((status < 200 || status > 299) && status !== 409) throw new CcError(`grant: ${status}`)
  // Read again: only the identity this grant was made on records it, and nothing written meanwhile is lost.
  const now = read(b)
  if (now?.identity === a.identity && !now.granted.includes(vm)) write(b, { ...now, granted: [...now.granted, vm] })
}

/** Revokes the grant on `vm` (its sandbox is deleted); missing counts as revoked. */
export const revokeGrant = async (b: ChiefBrainDO, vm: string): Promise<void> => {
  const a = read(b)
  if (!a) return
  const status = await access<number | null>(b, "grant.remove", a.identity, vm).catch(() => null)
  const now = read(b)
  if (status !== null && ((status >= 200 && status < 300) || status === 404) && now?.identity === a.identity) write(b, { ...now, granted: now.granted.filter((x) => x !== vm) })
}

/** A token with at least ROTATE_BEFORE_MS left: the stored one, or a new one (the old one is revoked). */
/** A token that stays valid for at least `needMs` more (a long exec polls its answer with it). */
const token = async (b: ChiefBrainDO, needMs = 0): Promise<string> => {
  const a = await identity(b)
  if (a.token && (a.expires_at ?? 0) - Date.now() > Math.max(ROTATE_BEFORE_MS, needMs + 60_000)) return a.token
  const expires = Date.now() + TOKEN_TTL_MS
  const minted = await access<{ status: number; id: string | null; token: string | null }>(b, "token.mint", a.identity, expires)
  if (!minted.token || !minted.id) throw new CcError(`token: ${minted.status}`)
  if (a.token_id) await access(b, "token.revoke", a.identity, a.token_id).catch(() => undefined)
  const now = read(b)
  if (now?.identity === a.identity) write(b, { ...now, token: minted.token, token_id: minted.id, expires_at: expires })
  return minted.token
}

export type ExecIn = { command: string; timeout_ms: number; user: (typeof LINUX_USERS)[number]; env?: Record<string, string>; stdin?: string }
type ExecOut = { status: number; polled: boolean; exit: number; stdout: string; stderr: string; message: string | null }
/**
 * exec-await on a sandbox as the Chief's identity (never the team key): its exit code (124 when the timeout killed
 * it), stdout and stderr. A call past 60 s is polled on the platform with the same token; an answer lost after the
 * command ran is never sent again.
 */
export const execAs = async (b: ChiefBrainDO, vm: string, x: ExecIn, retried = false): Promise<{ exit: number; stdout: string; stderr: string }> => {
  await grant(b, vm)
  const t = await token(b, x.timeout_ms + 15_000)
  const r = await access<ExecOut>(b, "execAs", { vm, token: t, command: x.command, timeoutMs: x.timeout_ms, user: x.user, ...(x.env ? { env: x.env } : {}), ...(x.stdin ? { stdin: x.stdin } : {}) })
  if (r.status === 401 || r.status === 403) {
    // A stored answer the token can no longer read: the command ran, so it is not sent again with a new token.
    if (r.polled) throw new CcError(`POST /exec-await: the answer was lost (${r.status}); the command may have run`)
    // A token or grant the provider no longer has (revoked, expired, lost): forget both here and try once more.
    if (!retried) {
      const a = read(b)
      if (a?.token_id) await access(b, "token.revoke", a.identity, a.token_id).catch(() => undefined)
      if (a) write(b, { identity: a.identity, granted: a.granted.filter((v) => v !== vm) })
      return execAs(b, vm, x, true)
    }
  }
  if (r.status !== 200) throw new CcError(`exec: ${r.status}${r.message ? ` ${r.message}` : ""}`)
  return { exit: r.exit, stdout: r.stdout, stderr: r.stderr }
}

/** The Chief is archived (or leaves the route): its identity goes, with every token and grant. */
export const revokeIdentity = async (b: ChiefBrainDO): Promise<boolean> => {
  const a = read(b)
  if (!a) return true
  const status = await access<number | null>(b, "identity.remove", a.identity).catch(() => null)
  if (status === null || !((status >= 200 && status < 300) || status === 404)) return false
  write(b, null)
  return true
}
