import type { AcpmuxMoved, AcpmuxRestartPause } from "../model";

/// Parse an acpmux `("mux", "moved", msg)` record (`server/place_set.rs`) into a transcript divider payload.
export function movedFromRecord(msg: Record<string, unknown>): AcpmuxMoved | undefined {
  const to = typeof msg.to === "string" ? msg.to.trim() : "";
  if (!to) return undefined;
  const from = typeof msg.from === "string" && msg.from.trim() ? msg.from.trim() : undefined;
  const machine = typeof msg.machine === "string" && msg.machine.trim() ? msg.machine.trim() : undefined;
  const why = typeof msg.why === "string" && msg.why.trim() ? msg.why.trim() : undefined;
  const fromMode = readFromMode(msg.undo);
  return {
    to,
    ...(from ? { from } : {}),
    ...(machine ? { machine } : {}),
    ...(why ? { why } : {}),
    ...(fromMode ? { fromMode } : {}),
  };
}

function readFromMode(undo: unknown): string | undefined {
  if (!undo || typeof undo !== "object") return undefined;
  const mode = (undo as Record<string, unknown>).mode;
  if (typeof mode === "string" && mode.trim()) return mode.trim().toLowerCase();
  if (mode && typeof mode === "object" && "machine" in mode) return "machine";
  return undefined;
}

/// Whether the move targets cmux Cloud (a fresh Cloud VM or the `"Cloud"` target label).
export function isCloudMoveTarget(moved: AcpmuxMoved): boolean {
  return moved.to.toLowerCase() === "cloud" || Boolean(moved.machine);
}

export type MovedDividerKind = "toCloud" | "returned" | "toMachine" | "updated" | "restarted";

/// Presentation model for a transcript handoff divider (`MovedDivider.tsx`):
/// - Moving to Cloud draws a cloud icon and `"Handed off to cloud"`.
/// - Returning from Cloud (or returning to the local machine) draws the device icon and `"Returned to {machine}"`.
/// - Moving to another named machine draws the device icon and `"Handed off to {machine}"`.
export function movedDividerKind(moved: AcpmuxMoved, localMachineName?: string): MovedDividerKind {
  if (isCloudMoveTarget(moved)) return "toCloud";
  const fromCloud =
    moved.fromMode === "cloud" ||
    moved.from?.toLowerCase() === "cloud" ||
    Boolean(moved.from && moved.from.toLowerCase().startsWith("cmux-"));
  const toLocal = Boolean(
    localMachineName && localMachineName.trim() && moved.to.toLowerCase() === localMachineName.trim().toLowerCase(),
  );
  if (fromCloud || toLocal) return "returned";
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

/// The pause in whole seconds, never 0 ("Updated cmux · 3 s"), rounded up as acpmux's own text is.
export function restartPauseSeconds(pause: AcpmuxRestartPause): number {
  return Math.max(1, Math.ceil(pause.gapMs / 1000));
}

/// The divider kind of a restart pause.
export function restartPauseKind(pause: AcpmuxRestartPause): MovedDividerKind {
  return pause.cause === "restart" ? "restarted" : "updated";
}
