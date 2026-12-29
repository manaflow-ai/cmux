import type { AcpmuxRow, AcpmuxSnapshot } from "./model";
import { drawsAsIs, streamingRowBlocked, textOnlyRow } from "./streamingRow";
import { inlineThoughtRows } from "./conversation/inlineThoughts";
import { keptPrefix } from "./conversation/prefixFlatMap";
import { sameButRows, toolRowOutputGrew } from "./liveToolOutput";

/// The index of the streaming reply's row when `next` differs from `drawn` only in that row's
/// text (HOT PATH AUDIT area F, row W1), else -1. Every other field compares by identity: the client
/// keeps the same objects while they do not change (direct.ts `publishedSummary`, `NO_CATALOG`,
/// subagentFold.ts `views`), so this is O(fields + rows), with no serialization. Drawn only while
/// the transcript draws that row as the client holds it (`drawsAsIs`) and no view that reads the
/// pane's rows is open (`streamingRowBlocked`), and never for text that holds the model's reasoning
/// (conversation/inlineThoughts.ts): the pane's shaping draws that as thoughts, the fast path would
/// paste it in as the reply.
// Reusable 1-element scratch arrays for single-row `textOnlyRow` checks (cleared immediately after use).
const ONE_SHOWN: AcpmuxRow[] = [undefined as unknown as AcpmuxRow];
const ONE_REPLY: AcpmuxRow[] = [undefined as unknown as AcpmuxRow];

export function streamedOnly(drawn: AcpmuxSnapshot, next: AcpmuxSnapshot): number {
  const before = drawn as unknown as Record<string, unknown>;
  const after = next as unknown as Record<string, unknown>;
  let afterCount = 0;
  for (const key in after) {
    if (!Object.hasOwn(after, key)) continue;
    afterCount += 1;
    if (key !== "rows" && (!Object.hasOwn(before, key) || !Object.is(before[key], after[key]))) return -1;
  }
  let beforeCount = 0;
  for (const key in before) {
    if (Object.hasOwn(before, key)) beforeCount += 1;
  }
  if (afterCount !== beforeCount) return -1;
  if (streamingRowBlocked()) return -1;
  const at = textOnlyRow(drawn.rows, next.rows);
  return at >= 0 && drawsAsIs(drawn.rows[at]!) && !inlineThoughtRows(next.rows[at]!) ? at : -1;
}

/// The streaming reply's text and a running command's output, moved on in one snapshot: a busy
/// agent prints while it writes, and the client draws both records in the same frame (direct.ts
/// `emitInFrame`), so the snapshot changes two rows and neither one-row path takes it. Every such
/// chunk redrew the whole pane: under the composer typing bench's L1 load (a reply streaming beside
/// 2,000 lines a second of command output) 322 of 322 chunks went through `redrawPane`, re-rendering
/// the pane, the transcript and its row frames, and a key typed meanwhile reached the screen in 31 ms
/// at p95 on WebKit (11-29 job 43d376f5b294983ea6fc46cc). Now each row draws its own store, as each
/// one-row path does: the reply from streamingRow.ts, the output from liveToolOutput.ts.
///
/// `received` is the snapshot before `next`; `drawn`, the one the pane drew. The rows `next` changes
/// from `received` are the reply and at most one call's row. The reply is judged against the pane's
/// drawn row (`textOnlyRow`'s test), the call against `received` (`toolOutputOnly`'s). A snapshot
/// that moved the reply alone, once this path left the call's drawn row behind, is taken here too.
/// Returns the reply's index and the call (none when only the reply moved), or undefined: the pane
/// draws.
export function streamedWithToolOutput(
  drawn: AcpmuxSnapshot,
  received: AcpmuxSnapshot,
  next: AcpmuxSnapshot,
): { at: number; call: ReturnType<typeof toolRowOutputGrew> } | undefined {
  const rows = next.rows;
  if (drawn.rows.length !== rows.length || received.rows.length !== rows.length) return undefined;
  if (streamingRowBlocked() || !sameButRows(received, next) || !sameButRows(drawn, next)) return undefined;
  let text = -1;
  let tool = -1;
  for (let index = rows.length - 1, kept = keptPrefix(received.rows, rows); index >= kept; index -= 1) {
    const after = rows[index]!;
    if (received.rows[index] === after) continue;
    if (after.kind === "assistant" && text < 0) text = index;
    else if (after.kind === "activity" && tool < 0) tool = index;
    else return undefined;
  }
  if (text < 0) return undefined;
  const shown = drawn.rows[text]!;
  const reply = rows[text]!;
  ONE_SHOWN[0] = shown;
  ONE_REPLY[0] = reply;
  const singleMatch = textOnlyRow(ONE_SHOWN, ONE_REPLY);
  ONE_SHOWN[0] = undefined as unknown as AcpmuxRow;
  ONE_REPLY[0] = undefined as unknown as AcpmuxRow;
  if (singleMatch !== 0 || !drawsAsIs(shown) || inlineThoughtRows(reply)) return undefined;
  if (tool < 0) return { at: text, call: undefined };
  // Last: the call's test keeps the end of the output it read (liveToolOutput.ts `namesSomething`).
  const call = toolRowOutputGrew(received.rows[tool], rows[tool]);
  return call ? { at: text, call } : undefined;
}
