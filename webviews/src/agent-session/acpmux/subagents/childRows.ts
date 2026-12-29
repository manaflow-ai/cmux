// A subagent's own view (the child view): its updates as transcript rows, by the parent
// transcript's rules in direct.ts. Its text is a reply, its thoughts and tool calls fold into
// activity rows, and the subagents it spawned between two pieces of its text draw as one group
// row, so nesting reads the same at every level.
import { backgroundTask, mergeToolItem, textFromContent, withRecipient } from "../toolActivity";
import { translate } from "../i18n";
import type { AcpmuxActivity, AcpmuxRow } from "../model";
import { isCompletedPlumbingTool, isPlumbingCall } from "../hiddenTools";
import { stripLeakedSystemMessage } from "../conversation/leakedSystemMessage";
import { SUBAGENTS, type Event, type Subagent } from "./subagentFold";

/// One of a subagent's own updates, or the point where it spawned a subagent.
export type ChildEntry = { event: Event; update?: any; spawned?: string; settled?: boolean };

/// The rows of subagent `id`'s view, in the order its updates came.
/// `version` is the view's version: a group row redraws whenever its subagents change.
export function childRows(
  id: string,
  entries: readonly ChildEntry[],
  agents: ReadonlyMap<string, Subagent>,
  version: number,
): AcpmuxRow[] {
  return new ChildRowView(id).update(entries, agents, version);
}

type Group = { row: string; ids: string[] };

const countsAsTool = (item: AcpmuxActivity | undefined): boolean =>
  item !== undefined && item.kind === "tool" && !isCompletedPlumbingTool(item.tool);

/// One subagent's append-only source log, folded once per entry. Keep unchanged rows and tool
/// items by identity so an expanded child group does no sibling render/output work per chunk.
/// A rebuilt session owns a fresh view; previously published rows/items are never mutated.
export class ChildRowView {
  private readonly rows = new Map<string, AcpmuxRow>();
  private readonly rawReplyText = new Map<string, string>();
  private readonly tools = new Map<string, string>();
  private readonly rowToolIndices = new Map<string, Map<string, number>>();
  private readonly plumbing = new Set<string>();
  private readonly groups: Group[] = [];
  private reply: string | undefined;
  private replyMessageId: string | undefined;
  private activity: string | undefined;
  private group: Group | undefined;
  private cursor = 0;
  /// The published streaming copy of the current reply, kept while its source row holds.
  private streamed: { source: AcpmuxRow; row: AcpmuxRow } | undefined;

  constructor(private readonly id: string) {}

  private toolIndexMap(rowId: string): Map<string, number> {
    let map = this.rowToolIndices.get(rowId);
    if (!map) {
      map = new Map();
      this.rowToolIndices.set(rowId, map);
    }
    return map;
  }

  update(entries: readonly ChildEntry[], agents: ReadonlyMap<string, Subagent>, version: number): AcpmuxRow[] {
    const { id, rows, tools, groups } = this;
    let { reply, replyMessageId, activity, group } = this;
    // A resume marks the already-folded tail entry settled after the fact.
    if (this.cursor > 0 && entries[this.cursor - 1]?.settled) reply = activity = undefined;
    if (this.cursor < entries.length) {
      // Copy-on-write sets scoped strictly to this `update()` call: rows/items cloned here have not
      // yet been published, so subsequent entries in the same batch update them in O(1) without
      // mutating any previously published snapshot.
      const ownedRows = new Set<string>();
      const ownedItems = new Set<string>();
      const ownedThoughtTail = new Set<string>();
      for (; this.cursor < entries.length; this.cursor += 1) {
        const { event, update, spawned, settled } = entries[this.cursor]!;
        if (spawned) {
          if (!group) {
            group = { row: `${id}:${SUBAGENTS}-${event.seq}`, ids: [] };
            groups.push(group);
            rows.set(group.row, { id: group.row, version: 1, at: event.at, kind: SUBAGENTS, subagents: [] });
            ownedRows.add(group.row);
          }
          group.ids.push(spawned);
          reply = undefined;
          activity = undefined;
          continue;
        }
        const kind = update?.sessionUpdate;
        const text = textFromContent(update?.content);
        if (kind === "omitted") {
          const rowId = `${id}:omitted-${event.seq}`;
          rows.set(rowId, {
            id: rowId,
            version,
            at: event.at,
            kind: "notice",
            text: translate("workflow.contentOmitted"),
          });
          ownedRows.add(rowId);
          reply = undefined;
          activity = undefined;
          group = undefined;
        } else if (kind === "user_message_chunk" && text) {
          const rowId = `${id}:user-${event.seq}`;
          rows.set(rowId, {
            id: rowId,
            version,
            at: event.at,
            kind: "user",
            text,
          });
          ownedRows.add(rowId);
          reply = undefined;
          activity = undefined;
          group = undefined;
        } else if (kind === "agent_message_chunk" && text) {
          const messageId = typeof update.messageId === "string" ? update.messageId : undefined;
          if (messageId && replyMessageId && messageId !== replyMessageId) {
            if (reply) {
              const prior = rows.get(reply);
              if (prior) {
                if (ownedRows.has(reply)) {
                  prior.version += 1;
                  prior.streaming = false;
                } else {
                  rows.set(reply, { ...prior, version: prior.version + 1, streaming: false });
                  ownedRows.add(reply);
                }
              }
            }
            reply = undefined;
          }
          const rowId = reply ?? `${id}:assistant-${event.seq}`;
          const existing = rows.get(rowId);
          const rawText = `${this.rawReplyText.get(rowId) ?? existing?.text ?? ""}${text}`;
          this.rawReplyText.set(rowId, rawText);
          const cleaned = stripLeakedSystemMessage(rawText);
          const trimmed = cleaned.length < rawText.length;
          if (existing && ownedRows.has(rowId)) {
            existing.version += 1;
            existing.text = cleaned;
            existing.trimmed = trimmed ? true : undefined;
            existing.streaming = false;
          } else {
            const nextRow: AcpmuxRow = {
              id: rowId,
              version: (existing?.version ?? 0) + 1,
              at: existing?.at ?? event.at,
              kind: "assistant",
              text: cleaned,
              streaming: false,
            };
            if (trimmed) nextRow.trimmed = true;
            rows.set(rowId, nextRow);
            ownedRows.add(rowId);
          }
          reply = rowId;
          if (messageId) replyMessageId = messageId;
          activity = undefined;
          group = undefined;
        } else if (kind === "agent_thought_chunk" && text) {
          const rowId = activity ?? `${id}:activity-${event.seq}`;
          const existing = rows.get(rowId);
          let items: AcpmuxActivity[];
          if (existing?.items && ownedItems.has(rowId)) {
            items = existing.items;
          } else {
            items = [...(existing?.items ?? [])];
            ownedItems.add(rowId);
            ownedThoughtTail.delete(rowId);
          }
          const last = items.length > 0 ? items[items.length - 1] : undefined;
          if (last?.kind === "thought" && !last.tool) {
            if (ownedThoughtTail.has(rowId)) {
              last.text += text;
              if (event.at !== undefined) last.endedAt = event.at;
            } else {
              const updatedThought: AcpmuxActivity = { ...last, text: last.text + text };
              if (event.at !== undefined) updatedThought.endedAt = event.at;
              items[items.length - 1] = updatedThought;
              ownedThoughtTail.add(rowId);
            }
          } else {
            const newThought: AcpmuxActivity = { kind: "thought", text };
            if (event.at !== undefined) {
              newThought.startedAt = event.at;
              newThought.endedAt = event.at;
            }
            items.push(newThought);
            ownedThoughtTail.add(rowId);
          }
          if (existing && ownedRows.has(rowId)) {
            existing.version += 1;
            existing.items = items;
          } else {
            rows.set(rowId, {
              id: rowId,
              version: (existing?.version ?? 0) + 1,
              at: existing?.at ?? event.at,
              kind: "activity",
              toolCount: existing?.toolCount ?? 0,
              items,
            });
            ownedRows.add(rowId);
          }
          activity = rowId;
          reply = undefined;
        } else if (kind === "tool_call" || kind === "tool_call_update") {
          const callId = String(update.toolCallId ?? `tool-${event.seq}`);
          if (kind === "tool_call") {
            if (isPlumbingCall(update)) this.plumbing.add(callId);
            else this.plumbing.delete(callId);
          }
          const plumbing = this.plumbing.has(callId) || isPlumbingCall(update);
          // A fresh start belongs to its current segment; delayed updates keep their recorded row.
          const recorded = tools.get(callId);
          const known = kind === "tool_call" && recorded !== activity ? undefined : recorded;
          // An update to a call whose start this view never saw, with no title, names nothing but the
          // call's raw id (Leo's subagent view opened on "toolu_01Rq…"): it draws no row.
          if (kind === "tool_call_update" && !known && !update.title) {
            if (settled) reply = activity = undefined;
            continue;
          }
          const rowId = known ?? activity ?? `${id}:activity-${event.seq}`;
          const existing = rows.get(rowId);
          let items: AcpmuxActivity[];
          if (existing?.items && ownedItems.has(rowId)) {
            items = existing.items;
          } else {
            items = [...(existing?.items ?? [])];
            ownedItems.add(rowId);
            ownedThoughtTail.delete(rowId);
          }
          const indexMap = this.toolIndexMap(rowId);
          const index = indexMap.get(callId) ?? -1;
          const prevItem = index >= 0 ? items[index] : undefined;
          const item = mergeToolItem(prevItem, withRecipient(update, event.msg?.params), callId, text, event.at);
          if (index >= 0) {
            items[index] = item;
          } else {
            indexMap.set(callId, items.length);
            items.push(item);
            ownedThoughtTail.delete(rowId);
          }
          const nextToolCount =
            (existing?.toolCount ?? 0) + (countsAsTool(item) ? 1 : 0) - (countsAsTool(prevItem) ? 1 : 0);
          if (existing && ownedRows.has(rowId)) {
            existing.version += 1;
            existing.toolCount = nextToolCount;
            existing.items = items;
          } else {
            rows.set(rowId, {
              id: rowId,
              version: (existing?.version ?? 0) + 1,
              at: existing?.at ?? event.at,
              kind: "activity",
              toolCount: nextToolCount,
              items,
            });
            ownedRows.add(rowId);
          }
          tools.set(callId, rowId);
          if (!known) activity = rowId;
          if (!plumbing) reply = undefined;
        } else if (kind === "background_task_update") {
          // A shell it ran in the background ends on the call that started it, as the chat's own do
          // (direct.ts `markBackgroundCall`): a shell stopped at its time limit, or that finished,
          // never reads as running in its view, Session Info or the tray. A late `running` leaves an
          // ended one as it is.
          const task = backgroundTask(update, event.at);
          const rowId = task ? tools.get(task.toolCallId) : undefined;
          const existing = rowId ? rows.get(rowId) : undefined;
          const index = rowId && task ? (this.rowToolIndices.get(rowId)?.get(task.toolCallId) ?? -1) : -1;
          const item = index >= 0 ? existing!.items![index]! : undefined;
          const tool = item?.tool;
          const ended = task?.state !== "running";
          if (
            task &&
            rowId &&
            existing &&
            item &&
            tool &&
            (ended || (tool.background?.state ?? "running") === "running")
          ) {
            let items: AcpmuxActivity[];
            if (ownedItems.has(rowId)) {
              items = existing.items!;
            } else {
              items = [...existing.items!];
              ownedItems.add(rowId);
              ownedThoughtTail.delete(rowId);
            }
            const background: NonNullable<NonNullable<AcpmuxActivity["tool"]>["background"]> = { state: task.state };
            if (task.reason) background.reason = task.reason;
            if (task.exitCode !== undefined) background.exitCode = task.exitCode;
            if (ended) background.endedAt = event.at;
            items[index] = {
              ...item,
              tool: {
                ...tool,
                background,
              },
            };
            if (ownedRows.has(rowId)) {
              existing.version += 1;
              existing.items = items;
            } else {
              rows.set(rowId, { ...existing, version: existing.version + 1, items });
              ownedRows.add(rowId);
            }
          }
        }
        if (settled) reply = activity = undefined;
      }
    }
    this.reply = reply;
    this.replyMessageId = replyMessageId;
    this.activity = activity;
    this.group = group;
    // Group rows list their subagents as they are now; a metadata-only update redraws the group
    // without replaying any child message, thought or tool content.
    for (let i = 0; i < groups.length; i += 1) {
      const { row, ids } = groups[i]!;
      const subagents: Subagent[] = [];
      for (let j = 0; j < ids.length; j += 1) {
        const found = agents.get(ids[j]!);
        if (found) subagents.push({ ...found });
      }
      rows.set(row, { ...rows.get(row)!, version, subagents });
    }
    const out: AcpmuxRow[] = [];
    for (const row of rows.values()) out.push(row);
    // A running child's open reply streams. Publish a copy so the folded row stays immutable,
    // and keep that copy while its source row holds.
    const source = reply && agents.get(id)?.state === "running" ? rows.get(reply) : undefined;
    if (!source) this.streamed = undefined;
    else {
      if (this.streamed?.source !== source) this.streamed = { source, row: { ...source, streaming: true } };
      const lastIndex = out.length - 1;
      const at = lastIndex >= 0 && out[lastIndex] === source ? lastIndex : out.indexOf(source);
      if (at >= 0) out[at] = this.streamed.row;
    }
    return out;
  }
}
