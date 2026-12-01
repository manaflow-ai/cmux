// Store-and-forward bounds per plan (PROTOCOL.md "Store and forward", "Limits per plan"). One lookup, on the
// server: no client branches on a plan. The free limits are the default for every signed-in account.
import { MAILBOX_HOLD_BYTES, MAILBOX_HOLD_LIMIT, MAILBOX_MAX_HOLD_MS } from "./push.ts"

/** What one account may hold for its Macs (items held longer than MAILBOX_TTL_MS). */
export interface MailboxLimits {
  /** Longest hold (ms); never past MAILBOX_MAX_HOLD_MS, which the Mac refuses beyond. */
  readonly holdMaxMs: number
  /** Queued items per (Mac, phone). */
  readonly holdItems: number
  /** Queued sealed characters per (Mac, phone). */
  readonly holdBytes: number
  /** Held posts per account per UTC day. */
  readonly perDay: number
}

export const FREE_MAILBOX_LIMITS: MailboxLimits = {
  holdMaxMs: MAILBOX_MAX_HOLD_MS,
  holdItems: MAILBOX_HOLD_LIMIT,
  holdBytes: MAILBOX_HOLD_BYTES,
  perDay: 500,
}

/** The plan whose limits apply; `free` until the Worker learns an account's plan. */
export const MAILBOX_DEFAULT_PLAN = "free"

const posInt = (v: unknown): v is number => Number.isInteger(v) && (v as number) > 0

/**
 * `raw` is the `MAILBOX_PLAN_LIMITS` env var: a JSON object keyed by plan, each value any of `holdMaxSec`,
 * `holdItems`, `holdBytes` and `perDay` (positive integers). A field that is absent or not a positive integer, a
 * plan that is not listed, or a value that is not JSON keeps the free limits; `holdMaxSec` is capped at 86400.
 */
export function mailboxLimits(raw: string | undefined, plan: string = MAILBOX_DEFAULT_PLAN): MailboxLimits {
  let table: unknown
  try {
    table = raw ? JSON.parse(raw) : undefined
  } catch {
    return FREE_MAILBOX_LIMITS
  }
  const row = table && typeof table === "object" ? (table as Record<string, unknown>)[plan] : undefined
  if (!row || typeof row !== "object") return FREE_MAILBOX_LIMITS
  const r = row as Record<string, unknown>
  const f = FREE_MAILBOX_LIMITS
  return {
    holdMaxMs: posInt(r.holdMaxSec) ? Math.min(r.holdMaxSec * 1000, MAILBOX_MAX_HOLD_MS) : f.holdMaxMs,
    holdItems: posInt(r.holdItems) ? r.holdItems : f.holdItems,
    holdBytes: posInt(r.holdBytes) ? r.holdBytes : f.holdBytes,
    perDay: posInt(r.perDay) ? r.perDay : f.perDay,
  }
}
