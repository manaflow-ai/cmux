// Who stopped a turn, from its `turn_result` (acpmux hub/stop_origin.rs).

/// A `turn_result`'s `stoppedBy` (hub/stop_origin.rs) when it is not the person's Stop. An old
/// daemon sends none: its stops read as the person's, as before.
export function stoppedByOf(value: unknown): { stoppedBy?: { kind: string; label?: string } } {
  if (!value || typeof value !== "object") return {};
  const { kind, label } = value as { kind?: unknown; label?: unknown };
  if (typeof kind !== "string" || !kind || kind === "person") return {};
  return { stoppedBy: { kind, ...(typeof label === "string" && label ? { label } : {}) } };
}
