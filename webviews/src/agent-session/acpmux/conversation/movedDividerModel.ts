import type { AcpmuxMoved } from "../model";

/// Parse an acpmux `("mux", "moved", msg)` record (`server/place_set.rs`) into a transcript divider payload.
export function movedFromRecord(msg: Record<string, unknown>): AcpmuxMoved | undefined {
  const to = typeof msg.to === "string" ? msg.to.trim() : "";
  if (!to) return undefined;
  const from = typeof msg.from === "string" && msg.from.trim() ? msg.from.trim() : undefined;
  const machine = typeof msg.machine === "string" && msg.machine.trim() ? msg.machine.trim() : undefined;
  const why = typeof msg.why === "string" && msg.why.trim() ? msg.why.trim() : undefined;
  const fromMode = readFromMode(msg.undo);
  const moveId = typeof msg.moveId === "string" && msg.moveId ? msg.moveId : undefined;
  return {
    to,
    ...(moveId ? { moveId } : {}),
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

export type MovedDividerKind = "toCloud" | "returned" | "toMachine";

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

/// Whether `msg` is the line a move writes when it failed (`failed: true`, `server/place_set.rs` `fail_line`): its
/// divider goes, as the chat never left.
export function isFailedMove(msg: Record<string, unknown>): boolean {
  return msg.failed === true;
}

/// The divider's words for a move to another machine (Leo, 2026-12-09: "reuse that display code we had for the
/// in-chat line breakers"): "Moving to {machine}…" while it runs, "Handed off to {machine} · 14s" once it landed.
export function movedSeconds(landedMs: number, locale?: string): string {
  const seconds = Math.max(1, Math.round(landedMs / 1000));
  return new Intl.NumberFormat(locale, { style: "unit", unit: "second", unitDisplay: "narrow" }).format(seconds);
}
