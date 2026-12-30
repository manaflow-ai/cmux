// The plan the person approved in this chat (acpmux `approvedPlan`, store.rs `ApprovedPlan`): acpmux
// keeps it once an allow on a plan approval reached the agent, and a newer approval replaces it. The
// pane shows it above the composer while the agent builds it (ApprovedPlanBand.tsx). Leo's row:
// "plan pane that stays during the build, editable plan sent back".
export type ApprovedPlan = {
  markdown: string;
  /** The person edited the plan before approving it, so this is their text, not the agent's. */
  edited: boolean;
  /** The approval it answered: a close is remembered against it, and a new approval shows again. */
  permissionId: string;
  turn?: number;
  at?: number;
};

/// The summary's `approvedPlan`, or undefined when it is missing or has no text.
export function approvedPlanOf(raw: unknown): ApprovedPlan | undefined {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return undefined;
  const value = raw as Record<string, unknown>;
  const markdown = typeof value.markdown === "string" ? value.markdown.trim() : "";
  const permissionId = typeof value.permissionId === "string" ? value.permissionId : "";
  if (!markdown || !permissionId) return undefined;
  const plan: ApprovedPlan = {
    markdown,
    edited: value.edited === true,
    permissionId,
  };
  if (typeof value.turn === "number") plan.turn = value.turn;
  if (typeof value.at === "number") plan.at = value.at;
  return plan;
}

// The plans the person closed on this device, as `chat:permissionId` (as recapDismissed.ts keeps
// recaps): a closed plan stays closed, and the next approved plan shows.
const CLOSED = "cmux.agentPane.approvedPlanClosed";
const MAX_CLOSED = 200;

const EMPTY_CLOSED: { list: readonly string[]; set: ReadonlySet<string> } = { list: [], set: new Set() };
let cachedClosed: { raw: string | null; list: readonly string[]; set: ReadonlySet<string> } | undefined;

function read(): { list: readonly string[]; set: ReadonlySet<string> } {
  try {
    const raw = globalThis.localStorage?.getItem(CLOSED) ?? null;
    if (cachedClosed && cachedClosed.raw === raw) return cachedClosed;
    const value: unknown = JSON.parse(raw ?? "[]");
    const list = Array.isArray(value) ? value.filter((key): key is string => typeof key === "string") : [];
    cachedClosed = { raw, list, set: new Set(list) };
    return cachedClosed;
  } catch {
    return EMPTY_CLOSED;
  }
}

export const approvedPlanKey = (chat: string, plan: ApprovedPlan) => `${chat}:${plan.permissionId}`;

export function approvedPlanClosed(key: string): boolean {
  return read().set.has(key);
}

export function rememberApprovedPlanClosed(key: string): void {
  try {
    const existing = read().list;
    if (existing.length > 0 && existing[existing.length - 1] === key) return;
    const kept: string[] = [];
    for (let i = 0; i < existing.length; i += 1) {
      const other = existing[i]!;
      if (other !== key) kept.push(other);
    }
    kept.push(key);
    const next = kept.length > MAX_CLOSED ? kept.slice(kept.length - MAX_CLOSED) : kept;
    const raw = JSON.stringify(next);
    const storage = globalThis.localStorage;
    if (!storage) return;
    if (storage.getItem(CLOSED) !== raw) storage.setItem(CLOSED, raw);
    cachedClosed = { raw, list: next, set: new Set(next) };
  } catch {
    // Storage refused: the plan is closed in this view only.
  }
}
