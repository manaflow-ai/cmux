import type { AcpmuxMoved, AcpmuxRestartPause } from "../model";

const UNICODE_WS_RE = /\s/;

function isWsAt(text: string, index: number): boolean {
  const c = text.charCodeAt(index);
  if (c <= 32) return c === 32 || (c >= 9 && c <= 13);
  if (c < 128) return false;
  return c === 0x00a0 || c === 0xfeff || (c >= 0x2000 && c <= 0x200a) || UNICODE_WS_RE.test(text[index]!);
}

function trimmedString(value: unknown): string | undefined {
  if (typeof value !== "string") return undefined;
  const len = value.length;
  if (len === 0) return undefined;
  if (!isWsAt(value, 0) && !isWsAt(value, len - 1)) return value;
  const trimmed = value.trim();
  return trimmed || undefined;
}

function isCloudLiteral(value: string): boolean {
  return (
    value.length === 5 &&
    (value.charCodeAt(0) | 32) === 99 /* c */ &&
    (value.charCodeAt(1) | 32) === 108 /* l */ &&
    (value.charCodeAt(2) | 32) === 111 /* o */ &&
    (value.charCodeAt(3) | 32) === 117 /* u */ &&
    (value.charCodeAt(4) | 32) === 100 /* d */
  );
}

function startsWithCmuxDash(value: string): boolean {
  return (
    value.length >= 5 &&
    (value.charCodeAt(0) | 32) === 99 /* c */ &&
    (value.charCodeAt(1) | 32) === 109 /* m */ &&
    (value.charCodeAt(2) | 32) === 117 /* u */ &&
    (value.charCodeAt(3) | 32) === 120 /* x */ &&
    value.charCodeAt(4) === 45 /* - */
  );
}

function equalsTrimmedIgnoreCase(target: string, candidate: string): boolean {
  let start = 0;
  let end = candidate.length;
  while (start < end && isWsAt(candidate, start)) start += 1;
  while (end > start && isWsAt(candidate, end - 1)) end -= 1;
  const len = end - start;
  if (len === 0) return false;
  if (target.length !== len) {
    // Non-ASCII case folding can change UTF-16 length (e.g. İ -> i\u0307); only fall back when non-ASCII exists.
    for (let i = 0; i < target.length; i += 1) {
      if (target.charCodeAt(i) >= 128) return target.toLowerCase() === candidate.slice(start, end).toLowerCase();
    }
    for (let i = start; i < end; i += 1) {
      if (candidate.charCodeAt(i) >= 128) return target.toLowerCase() === candidate.slice(start, end).toLowerCase();
    }
    return false;
  }
  for (let i = 0; i < len; i += 1) {
    const a = target.charCodeAt(i);
    const b = candidate.charCodeAt(start + i);
    if (a === b) continue;
    if (a >= 128 || b >= 128) return target.toLowerCase() === candidate.slice(start, end).toLowerCase();
    const la = a >= 65 && a <= 90 ? a + 32 : a;
    const lb = b >= 65 && b <= 90 ? b + 32 : b;
    if (la !== lb) return false;
  }
  return true;
}

/// Parse an acpmux `("mux", "moved", msg)` record (`server/place_set.rs`) into a transcript divider payload.
export function movedFromRecord(msg: Record<string, unknown>): AcpmuxMoved | undefined {
  const to = trimmedString(msg.to);
  if (!to) return undefined;
  const moved: AcpmuxMoved = { to };
  const from = trimmedString(msg.from);
  if (from) moved.from = from;
  const machine = trimmedString(msg.machine);
  if (machine) moved.machine = machine;
  const why = trimmedString(msg.why);
  if (why) moved.why = why;
  const fromMode = readFromMode(msg.undo);
  if (fromMode) moved.fromMode = fromMode;
  return moved;
}

function readFromMode(undo: unknown): string | undefined {
  if (!undo || typeof undo !== "object") return undefined;
  const mode = (undo as Record<string, unknown>).mode;
  const trimmed = trimmedString(mode);
  if (trimmed) return trimmed.toLowerCase();
  if (mode && typeof mode === "object" && "machine" in mode) return "machine";
  return undefined;
}

/// Whether the move targets cmux Cloud (a fresh Cloud VM or the `"Cloud"` target label).
export function isCloudMoveTarget(moved: AcpmuxMoved): boolean {
  return Boolean(moved.machine) || isCloudLiteral(moved.to);
}

export type MovedDividerKind = "toCloud" | "returned" | "toMachine" | "updated" | "restarted";

/// Presentation model for a transcript handoff divider (`MovedDivider.tsx`):
/// - Moving to Cloud draws a cloud icon and `"Handed off to cloud"`.
/// - Returning from Cloud (or returning to the local machine) draws the device icon and `"Returned to {machine}"`.
/// - Moving to another named machine draws the device icon and `"Handed off to {machine}"`.
export function movedDividerKind(moved: AcpmuxMoved, localMachineName?: string): MovedDividerKind {
  if (isCloudMoveTarget(moved)) return "toCloud";
  const from = moved.from;
  const fromCloud =
    moved.fromMode === "cloud" || (from !== undefined && (isCloudLiteral(from) || startsWithCmuxDash(from)));
  if (fromCloud) return "returned";
  if (localMachineName && equalsTrimmedIgnoreCase(moved.to, localMachineName)) return "returned";
  return "toMachine";
}

/// Parse an acpmux `("mux", "restart_pause", msg)` record (`update_turns.rs` `pause_line`): the turn
/// went on in the next daemon after a pause of `gapMs`. Leo, 2026-12-09: "worst case is just a
/// graceful pause and resume ... reuse that display code we had for the in-chat line breakers."
export function restartPauseFromRecord(msg: Record<string, unknown>): AcpmuxRestartPause | undefined {
  const gapMs = typeof msg.gapMs === "number" && Number.isFinite(msg.gapMs) ? msg.gapMs : undefined;
  if (gapMs === undefined || gapMs <= 0) return undefined;
  return { cause: msg.cause === "restart" ? "restart" : "update", gapMs };
}

/// The pause to the nearest second, never 0 ("Updated cmux · 3 s"), as acpmux's own text is.
export function restartPauseSeconds(pause: AcpmuxRestartPause): number {
  return Math.max(1, Math.round(pause.gapMs / 1000));
}

/// The divider kind of a restart pause.
export function restartPauseKind(pause: AcpmuxRestartPause): MovedDividerKind {
  return pause.cause === "restart" ? "restarted" : "updated";
}
