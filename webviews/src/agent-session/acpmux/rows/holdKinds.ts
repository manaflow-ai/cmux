// The v1 attach of a chat whose rows come from the store (decision 276 a): the hold, which reads no
// log and streams only these kinds, each one the page's own state and never a row
// (acpmux-book/src/translate/kinds.rs, `PageState`). holdKinds.test.ts holds the list to that table.
// Of `subsession` the page reads only its `limits` event on a hold (`holdReads`).
import type { AttachParams } from "../protocol/generated/types";

/// Exact kinds, sorted. acpmux takes at most `HOLD_MAX_KINDS` and no category (server/requests.rs
/// `hold_attach_filter`).
export const HOLD_KINDS: readonly string[] = [
  "available_commands_update",
  "bookmarks",
  "config_option_update",
  "current_mode_update",
  "in_cloud",
  "race",
  "session_info_update",
  "status",
  "subsession",
  "usage_limits",
  "usage_update",
];
export const HOLD_MAX_KINDS = 16;
/// acpmux's names for many kinds at once, which a hold refuses.
const CATEGORIES = new Set(["transcript", "mux", "wire", "all"]);

/// The hold's params: acpmux's `AttachParams` with `hold` set, only the keys a hold sends (each one the
/// relay's params rule checks).
export type HoldAttach = Pick<
  AttachParams,
  "sessionId" | "hold" | "eventStream" | "kinds" | "visible" | "attending"
> & {
  hold: true;
  eventStream: true;
  kinds: string[];
  visible: boolean;
  attending: boolean;
};

/// The hold's params, or none when its kinds are not exact page-state kinds within the bound: the
/// page sends no hold it would have to take back.
export function holdAttach(
  sessionId: string,
  visible: boolean,
  kinds: readonly string[] = HOLD_KINDS,
  attending = true,
): HoldAttach | undefined {
  if (kinds.length > HOLD_MAX_KINDS || kinds.some((kind) => !kind || CATEGORIES.has(kind))) return undefined;
  return { sessionId, hold: true, eventStream: true, kinds: [...kinds], visible, attending };
}

/// Whether the cmux host refused the hold as malformed: a host whose params rule does not take
/// `hold` (AcpmuxPaneMethods+Params.swift, cmux-agent-pane-policy policy.json) answers
/// `transport.intent_invalid`. Asking the hold again gets the same answer; the chat opens on v1.
export function holdAttachRefused(error: unknown): boolean {
  return (error as { code?: unknown } | null)?.code === "transport.intent_invalid";
}

/// What of a record streamed on a hold the page reads: a `subsession` record only as its `limits`.
export function holdReads(event: { kind?: unknown; msg?: { event?: unknown } }): boolean {
  return event.kind !== "subsession" || event.msg?.event === "limits";
}

/// How many records of each kind a chat on the hold keeps in the client's log (direct.ts `holdLive`).
/// Every kind on the hold is page state that a newer record of it says again whole (the usage, the
/// status, the command list, the config, the mode, the title), and none is a row: the store draws the
/// rows. Kept without a bound, a chat left open streamed one usage or status record per step into the
/// log for as long as it ran, in the renderer every chat page shares (2026-11-19: 4 GB). A few of each
/// kind stay, the newest, so a fold again of the log ends on the same page state.
export const HOLD_RECORDS_PER_KIND = 8;
