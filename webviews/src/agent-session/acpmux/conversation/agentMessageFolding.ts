// Display folding for the transcript's received agent messages. The daemon rows stay unchanged;
// this is a view projection so reply, retry, pin and copy actions keep their original row ids.
import { AGENT_MESSAGE_GROUP, type AcpmuxRow } from "../model";

const MIN_GROUP_SIZE = 3;

export type AgentMessageFoldCache = {
  source?: readonly AcpmuxRow[];
  expanded?: ReadonlySet<string>;
  output: AcpmuxRow[];
  boundaries: number[];
  sourceIndices: number[];
  groupSlots: number[];
  groupOffsets: number[];
};

export const newAgentMessageFoldCache = (): AgentMessageFoldCache => ({
  output: [],
  boundaries: [0],
  sourceIndices: [],
  groupSlots: [],
  groupOffsets: [],
});

const isReceived = (row: AcpmuxRow | undefined): boolean => row?.incoming?.kind === "message";

const groupId = (rows: readonly AcpmuxRow[], start: number): string =>
  `agent-message-group:${rows[start]!.id}`;

function groupRow(
  rows: readonly AcpmuxRow[],
  start: number,
  end: number,
  expanded: ReadonlySet<string>,
): AcpmuxRow {
  const id = groupId(rows, start);
  const lastIncoming = rows[end - 1]!.incoming;
  return {
    id,
    version: rows.slice(start, end).reduce((version, row) => Math.max(version, row.version), 0),
    at: rows[start]!.at,
    kind: AGENT_MESSAGE_GROUP,
    text: lastIncoming?.kind === "message" ? lastIncoming.message.text : undefined,
    agentMessageGroup: { rows: rows.slice(start, end), expanded: expanded.has(id) },
    untyped: true,
  };
}

function fullFold(
  rows: readonly AcpmuxRow[],
  expanded: ReadonlySet<string>,
  cache: AgentMessageFoldCache,
): AcpmuxRow[] {
  const output: AcpmuxRow[] = [];
  const boundaries = [0];
  const sourceIndices: number[] = [];
  const groupSlots: number[] = [];
  const groupOffsets: number[] = [];
  for (let index = 0; index < rows.length;) {
    if (!isReceived(rows[index])) {
      output.push(rows[index]!);
      sourceIndices.push(output.length - 1);
      groupSlots.push(-1);
      groupOffsets.push(-1);
      boundaries.push(output.length);
      index += 1;
      continue;
    }
    let end = index + 1;
    while (end < rows.length && isReceived(rows[end])) end += 1;
    if (end - index < MIN_GROUP_SIZE) {
      for (let child = index; child < end; child += 1) {
        output.push(rows[child]!);
        sourceIndices.push(output.length - 1);
        groupSlots.push(-1);
        groupOffsets.push(-1);
        boundaries.push(output.length);
      }
    } else {
      const id = groupId(rows, index);
      if (expanded.has(id)) {
        output.push(groupRow(rows, index, end, expanded));
        const slot = output.length - 1;
        for (let child = index; child < end; child += 1) {
          sourceIndices.push(-1);
          groupSlots.push(slot);
          groupOffsets.push(child - index);
        }
        boundaries.push(output.length);
        for (let child = index; child < end; child += 1) {
          output.push(rows[child]!);
          sourceIndices[child] = output.length - 1;
          boundaries.push(output.length);
        }
      } else {
        output.push(groupRow(rows, index, end, expanded));
        const slot = output.length - 1;
        for (let child = index; child < end; child += 1) {
          sourceIndices.push(-1);
          groupSlots.push(slot);
          groupOffsets.push(child - index);
          boundaries.push(output.length);
        }
      }
    }
    index = end;
  }
  cache.output = output;
  cache.boundaries = boundaries;
  cache.sourceIndices = sourceIndices;
  cache.groupSlots = groupSlots;
  cache.groupOffsets = groupOffsets;
  cache.source = rows;
  cache.expanded = expanded;
  return output;
}

/**
 * Projects received-message runs into one group row. Stable source prefixes are reused when a
 * snapshot only changes or appends its tail, so a streamed token does not walk every transcript
 * row. A group toggle intentionally rebuilds once because it changes the visible row set.
 */
export function foldAgentMessageRows(
  rows: readonly AcpmuxRow[],
  expanded: ReadonlySet<string>,
  cache: AgentMessageFoldCache,
  changedFrom?: number,
): AcpmuxRow[] {
  if (cache.source === rows && cache.expanded === expanded) return cache.output;
  const previous = cache.source;
  if (!previous || cache.expanded !== expanded || !previous.length || !rows.length)
    return fullFold(rows, expanded, cache);

  // The transcript supplies the first changed source row. A same-length update with the same id
  // is a token/revision change: update just that visible slot. Without this boundary we must fold
  // again; a matching final row is not evidence that an earlier row stayed unchanged.
  if (changedFrom !== undefined && changedFrom < rows.length && rows.length === previous.length) {
    if (changedFrom < 0 || rows[changedFrom]!.id !== previous[changedFrom]!.id) return fullFold(rows, expanded, cache);
    const outputIndex = cache.sourceIndices[changedFrom] ?? -1;
    if (outputIndex >= 0) cache.output[outputIndex] = rows[changedFrom]!;
    const groupIndex = cache.groupSlots[changedFrom] ?? -1;
    if (groupIndex >= 0) {
      const group = cache.output[groupIndex]!;
      const children = group.agentMessageGroup?.rows as AcpmuxRow[] | undefined;
      const offset = cache.groupOffsets[changedFrom] ?? -1;
      if (children && offset >= 0) {
        children[offset] = rows[changedFrom]!;
        const last = rows[changedFrom]!.incoming;
        cache.output[groupIndex] = {
          ...group,
          version: Math.max(group.version, rows[changedFrom]!.version),
          ...(offset === children.length - 1 && last?.kind === "message" ? { text: last.message.text } : {}),
        };
      }
    }
    cache.source = rows;
    return cache.output;
  }

  // A structural append is the only other incremental path. The explicit boundary is required:
  // checking the old tail alone would accept a stale prefix after an earlier correction.
  const append = changedFrom === previous.length && rows.length > previous.length;
  if (!append) return fullFold(rows, expanded, cache);
  let start = Math.max(0, previous.length - 1);
  while (start > 0 && isReceived(previous[start - 1])) start -= 1;
  if (start >= cache.boundaries.length) return fullFold(rows, expanded, cache);

  const prefix = cache.output.slice(0, cache.boundaries[start]);
  const tailCache = newAgentMessageFoldCache();
  const tail = fullFold(rows.slice(start), expanded, tailCache);
  cache.output = [...prefix, ...tail];
  cache.boundaries = [
    ...cache.boundaries.slice(0, start + 1),
    ...tailCache.boundaries.slice(1).map((n) => n + prefix.length),
  ];
  cache.sourceIndices = [
    ...cache.sourceIndices.slice(0, start),
    ...tailCache.sourceIndices.map((index) => (index < 0 ? -1 : index + prefix.length)),
  ];
  cache.groupSlots = [
    ...cache.groupSlots.slice(0, start),
    ...tailCache.groupSlots.map((index) => (index < 0 ? -1 : index + prefix.length)),
  ];
  cache.groupOffsets = [...cache.groupOffsets.slice(0, start), ...tailCache.groupOffsets];
  cache.source = rows;
  cache.expanded = expanded;
  return cache.output;
}
