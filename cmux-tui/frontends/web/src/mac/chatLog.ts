// An acpmux event log as the messages a person reads. The log is append-only and ordered by `seq`,
// so folding it again from a longer prefix always gives the same start.

export interface ChatRecord {
  seq: number;
  kind: string;
  msg?: {
    params?: {
      prompt?: { type?: string; text?: string; _meta?: { acpmux?: { attribution?: boolean } } }[];
      update?: {
        content?: { type?: string; text?: string } | unknown[];
        toolCallId?: string;
        title?: string;
        status?: string;
      };
    };
  };
}

export type ChatItem =
  | { type: "user"; id: number; text: string }
  | { type: "agent"; id: number; text: string }
  | { type: "tool"; id: number; call: string; title: string; status: string };

export function foldChat(records: readonly ChatRecord[]): { items: ChatItem[]; working: boolean } {
  const items: ChatItem[] = [];
  const tools = new Map<string, number>();
  let working = false;
  for (const { seq, kind, msg } of records) {
    const update = msg?.params?.update;
    if (kind === "session/prompt") {
      // acpmux adds a line that names the sender; the person did not write it.
      const text = (msg?.params?.prompt ?? [])
        .filter((part) => part.type === "text" && !part._meta?.acpmux?.attribution)
        .map((part) => part.text ?? "")
        .join("\n")
        .trim();
      if (text) items.push({ type: "user", id: seq, text });
      working = true;
    } else if (kind === "turn_started") working = true;
    else if (kind === "turn_end") working = false;
    else if (kind === "agent_message_chunk") {
      const text = update?.content && !Array.isArray(update.content) ? (update.content.text ?? "") : "";
      const last = items.at(-1);
      if (last?.type === "agent") items[items.length - 1] = { ...last, text: last.text + text };
      else if (text) items.push({ type: "agent", id: seq, text });
    } else if ((kind === "tool_call" || kind === "tool_call_update") && update?.toolCallId) {
      const at = tools.get(update.toolCallId);
      const old = at === undefined ? undefined : items[at];
      if (at !== undefined && old?.type === "tool")
        items[at] = { ...old, title: update.title || old.title, status: update.status || old.status };
      else {
        tools.set(update.toolCallId, items.length);
        items.push({
          type: "tool",
          id: seq,
          call: update.toolCallId,
          title: update.title ?? "",
          status: update.status ?? "",
        });
      }
    }
  }
  return { items, working };
}

/** Joins two runs of the log, each in order, without repeating a record both hold. */
export function mergeRecords(current: readonly ChatRecord[], more: readonly ChatRecord[]): ChatRecord[] {
  const bySeq = new Map(current.map((record) => [record.seq, record]));
  for (const record of more) bySeq.set(record.seq, record);
  return [...bySeq.values()].sort((a, b) => a.seq - b.seq);
}
