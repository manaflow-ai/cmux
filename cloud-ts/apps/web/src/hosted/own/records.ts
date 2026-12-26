import type { ChatEvent, PromptPart, QuestionField, StoredEvent } from "@cloud-ts/protocol";
import { UpdateMapper } from "../../../../machine/src/agents/map.ts";
import { idOf, list, rec, words } from "./mac.ts";

// An agent chat of an own Mac as the page's own chat events. The Mac's session keeps a chat as
// records: what the agent sent (`dir: "in"`, an ACP update, which the page already knows how to
// map) and what the Mac added (`dir: "mux"`: prompts, the queue, turns, requests).

export type ChatRecord = { seq: number; at: number; dir: string; kind: string; msg: Record<string, unknown> };
export function readRecord(v: unknown): ChatRecord | null {
  const r = rec(v);
  const seq = idOf(r.seq);
  return seq === null ? null : { seq, at: idOf(r.at) ?? 0, dir: words(r.dir), kind: words(r.kind), msg: rec(r.msg) };
}

/** What the Mac asks before a tool runs, or a question of the agent, as its card. */
export function request(msg: Record<string, unknown>): ChatEvent | null {
  const id = words(msg.permissionId);
  const { options, toolCall } = rec(msg.request);
  const call = rec(toolCall);
  if (!id) return null;
  const asked = list(rec(rec(rec(call._meta).acpmux).question).items);
  if (asked.length)
    return {
      t: "question",
      id,
      message: "",
      fields: asked.map((q, i): QuestionField => {
        const from = list(q.options);
        return {
          key: words(q.id) || `q${i}`,
          title: words(q.prompt, q.header) || "Question",
          kind: !from.length ? "text" : q.multiSelect === true ? "multiselect" : "select",
          options: from.map((o) => ({ value: words(o.id, o.label), label: words(o.label, o.id), ...(words(o.detail) ? { description: words(o.detail) } : {}) })),
        };
      }),
    };
  const [tool] = new UpdateMapper().map({ ...call, sessionUpdate: "tool_call" });
  return {
    t: "permission",
    id,
    title: words(call.title) || "Permission",
    options: list(options).map((o) => ({ id: words(o.optionId), label: words(o.name, o.optionId), kind: words(o.kind) })),
    ...(tool?.t === "tool" ? { tool: { kind: tool.kind, content: tool.content, input: tool.input } } : {}),
  };
}

const steps = (events: ChatEvent[], r: ChatRecord): StoredEvent[] => events.map((ev, i) => ({ seq: r.seq + i / 1_000, ts: r.at, ev }));

/** Maps the records of one chat, oldest first. */
export class RecordMapper {
  private readonly updates = new UpdateMapper();
  private readonly prompts = new Set<string>();
  private readonly questions = new Set<string>();
  private queue: { id: string; text: string }[] = [];

  /** `mine`: the pictures of a prompt this page sent. The Mac names a picture, and does not send it back. */
  constructor(private readonly mine: (prompt: string) => PromptPart[] | undefined = () => undefined) {}

  map(r: ChatRecord): StoredEvent[] {
    if (r.dir === "in") return r.kind.endsWith(".replay") ? [] : steps(this.updates.map(rec(rec(r.msg.params).update)), r);
    return r.dir === "mux" ? steps(this.own(r.kind, r.msg), r) : [];
  }

  private own(kind: string, msg: Record<string, unknown>): ChatEvent[] {
    const id = words(msg.promptId);
    switch (kind) {
      case "user_message": {
        // A line that the agent's own program wrote into the chat is no prompt.
        if ((words(rec(msg._meta).lineOrigin) || "person") !== "person") return [];
        // The Mac says a prompt again when it leaves the queue.
        return this.prompts.has(id) ? [{ t: "turn_start", id }] : [this.prompt(id, msg)];
      }
      case "queued":
        if (!id || this.prompts.has(id)) return [];
        return [this.prompt(id, msg), this.queued([...this.queue, { id, text: words(msg.text) }])];
      case "dequeued":
      case "queue_removed":
        return [this.queued(this.queue.filter((q) => q.id !== id))];
      case "prompt_refused":
        return [this.queued(this.queue.filter((q) => q.id !== id)), { t: "error", message: `Not sent: ${words(msg.error) || "this Mac refused the message."}` }];
      case "turn_started":
        return [{ t: "status", status: "working" }];
      case "turn_result": {
        const status = words(msg.status);
        const error = words(msg.error);
        return [...(error ? [{ t: "error", message: error } as const] : []), { t: "turn_end", stop: status === "completed" ? words(msg.stopReason) || "end_turn" : status || "failed" }];
      }
      case "permission_request": {
        const asked = request(msg);
        if (asked?.t === "question") this.questions.add(asked.id);
        return asked ? [asked] : [];
      }
      case "permission_decision":
      case "permission_auto": {
        const card = words(msg.permissionId);
        const outcome = rec(msg.outcome);
        const chosen = words(outcome.optionId, msg.optionId, outcome.outcome) || "cancelled";
        if (!this.questions.has(card)) return [{ t: "resolved", id: card, kind: "permission", outcome: chosen }];
        return [{ t: "resolved", id: card, kind: "question", outcome: /cancel/.test(chosen) ? "cancel" : /reject/.test(chosen) ? "decline" : "accept" }];
      }
      default:
        return [];
    }
  }
  private prompt(id: string, msg: Record<string, unknown>): ChatEvent {
    if (id) this.prompts.add(id);
    const sent = id ? this.mine(id) : undefined;
    // A picture that another client sent has no bytes here: it is named.
    const content = sent ?? list(msg.images).map((_, i): PromptPart => ({ type: "file", name: `Image ${i + 1}` }));
    return { t: "user", text: words(msg.text), ...(id ? { id } : {}), ...(content.length ? { content } : {}), ...(msg.steer === true ? { steer: true } : {}) };
  }
  private queued(items: { id: string; text: string }[]): ChatEvent {
    this.queue = items;
    return { t: "queue", items };
  }
}
