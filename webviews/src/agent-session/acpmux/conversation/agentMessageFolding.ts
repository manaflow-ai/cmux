// Display projection only: original message/tool ids and actions return when a run opens. Group
// membership changes on arrival/removal/reorder or disclosure changes, never on streaming tokens.
import { AGENT_MESSAGE_GROUP, type AcpmuxRow } from "../model";
import { agentMessage } from "./agentMessages";
import { noteRowsChange, rowsChangeFrom } from "./rowChanges";

type MessageRun = { direction: "received" | "sent"; names: string[]; count: number; text: string };
const classified = new WeakMap<AcpmuxRow, MessageRun | null>();
function messages(row: AcpmuxRow): MessageRun | undefined {
  if (classified.has(row)) return classified.get(row) ?? undefined;
  let run: MessageRun | undefined;
  if (row.incoming?.kind === "message") {
    const message = row.incoming.message;
    run = { direction: "received", names: [message.name], count: 1, text: message.text };
  } else if (row.kind === "activity" && row.items?.length) {
    const sent = row.items.map((item) => item.tool && agentMessage(item.tool));
    if (sent.every(Boolean))
      run = {
        direction: "sent",
        names: sent.map((item) => item!.to ?? ""),
        count: sent.length,
        text: sent.at(-1)!.text,
      };
  }
  classified.set(row, run ?? null);
  return run;
}
type Slot = { child: number; group: number; last: number };
export type AgentMessageFoldCache = {
  source?: readonly AcpmuxRow[];
  expanded?: ReadonlySet<string>;
  output: AcpmuxRow[];
  spare: AcpmuxRow[];
  dirty: Set<number>;
  slots: Slot[];
  revision: number;
  groupFor: Map<string, string>;
};
export const newAgentMessageFoldCache = (): AgentMessageFoldCache => ({
  output: [],
  spare: [],
  dirty: new Set(),
  slots: [],
  revision: 0,
  groupFor: new Map(),
});

function rebuild(rows: readonly AcpmuxRow[], expanded: ReadonlySet<string>, cache: AgentMessageFoldCache): AcpmuxRow[] {
  const output: AcpmuxRow[] = [];
  cache.slots = [];
  cache.groupFor.clear();
  for (let start = 0; start < rows.length;) {
    const run = messages(rows[start]!);
    let end = start + 1;
    let count = run?.count ?? 0;
    while (run && end < rows.length) {
      const next = messages(rows[end]!);
      if (next?.direction !== run.direction) break;
      count += next.count;
      end += 1;
    }
    const group = run && count >= 3 ? output.length : -1;
    const id = `agent-message-group:${rows[start]!.id}`;
    if (group >= 0 && run) {
      const names = new Set<string>();
      for (let index = start; index < end; index += 1)
        for (const name of messages(rows[index]!)!.names) if (name) names.add(name);
      output.push({
        id,
        at: rows[start]!.at,
        kind: AGENT_MESSAGE_GROUP,
        version: ++cache.revision,
        agentMessageGroup: { count, names: [...names], direction: run.direction },
        text: messages(rows[end - 1]!)!.text,
        untyped: true,
      });
    }
    for (let index = start; index < end; index += 1) {
      const child = group < 0 || expanded.has(id) ? output.length : -1;
      if (child >= 0) output.push(rows[index]!);
      cache.slots.push({ child, group, last: end - 1 });
      if (group >= 0) cache.groupFor.set(rows[index]!.id, id);
    }
    start = end;
  }
  cache.source = rows;
  cache.expanded = expanded;
  cache.output = output;
  cache.spare = output.slice(); // Once per structural change, never per token.
  cache.dirty.clear();
  return output;
}

// Like the minimap layout cache, alternate buffers preserve the immediately previous snapshot.
// The explicit first-changed contract bounds token work to the changed suffix. Unknown steps
// compare objects for correctness; a matching tail id never establishes prefix validity.
export function foldAgentMessageRows(
  rows: readonly AcpmuxRow[],
  expanded: ReadonlySet<string>,
  cache: AgentMessageFoldCache,
): AcpmuxRow[] {
  const previous = cache.source;
  if (previous === rows && cache.expanded === expanded) return cache.output;
  if (!previous || cache.expanded !== expanded || rows.length !== previous.length)
    return rebuild(rows, expanded, cache);
  let from = rowsChangeFrom(rows, previous) ?? 0;
  while (from < rows.length && rows[from] === previous[from]) from += 1;
  for (let index = from; index < rows.length; index += 1) {
    if (rows[index] === previous[index]) continue;
    const before = messages(previous[index]!);
    const after = messages(rows[index]!);
    if (
      rows[index]!.id !== previous[index]!.id ||
      before?.direction !== after?.direction ||
      before?.count !== after?.count ||
      before?.names.join("\0") !== after?.names.join("\0")
    )
      return rebuild(rows, expanded, cache);
  }
  const output = cache.spare;
  for (const slot of cache.dirty) output[slot] = cache.output[slot]!;
  const dirty = new Set<number>();
  let outputFrom = output.length;
  for (let index = from; index < rows.length; index += 1) {
    if (rows[index] === previous[index]) continue;
    const slot = cache.slots[index]!;
    if (slot.child >= 0) {
      output[slot.child] = rows[index]!;
      dirty.add(slot.child);
    }
    if (slot.group >= 0) {
      const header = output[slot.group]!;
      output[slot.group] = { ...header, version: ++cache.revision, text: messages(rows[slot.last]!)!.text };
      dirty.add(slot.group);
    }
  }
  for (const slot of dirty) outputFrom = Math.min(outputFrom, slot);
  noteRowsChange(cache.output, output, outputFrom);
  cache.spare = cache.output;
  cache.output = output;
  cache.source = rows;
  cache.dirty = dirty;
  return output;
}
