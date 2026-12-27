import type { PromptPart, ToMachine } from "@cloud-ts/protocol";
import type { SqlDb } from "./sql.ts";

export type NamedMessage = Extract<ToMachine, { mid?: string }>;
/** One message and its thread's machine. `on`: the link it last went out on; null where there was none, or in an earlier life of the plane. */
export type UnheardMessage<Link> = { threadId: string; machineId: string; on: Link | null; at: number; msg: NamedMessage; sends: number; dispatchEpoch?: string | null };

/**
 * What is older when a plane starts is dropped. Rows can lie here for days: a plane from before this table leaves them,
 * and a Stop or a setting from then would act on a chat that has long gone on.
 */
export const UNHEARD_KEEP_MS = 10 * 60_000;

/**
 * What of a message is written down, field by field: a new field is not, until it is named here. Undefined: nothing.
 * Never a session's env (`resume.env`): it holds an environment's variables, which are sealed where they are stored,
 * and the model route's key. `resume` is made anew when the message goes out.
 */
function kept(m: NamedMessage): NamedMessage | undefined {
  const { sessionId, mid } = m;
  switch (m.op) {
    case "session.prompt": // Its words and files are in the chat's events already (`written`).
      return { op: m.op, sessionId, mid, text: "", promptId: m.promptId, steer: m.steer };
    case "session.answer": // What was typed into a form can be a password. Its question stays open in the chat.
      return m.content ? undefined : { op: m.op, sessionId, mid, requestId: m.requestId, action: m.action };
    case "session.permission":
      return { op: m.op, sessionId, mid, requestId: m.requestId, optionId: m.optionId };
    case "session.config": // As in the thread's own record.
      return { op: m.op, sessionId, mid, model: m.model, effort: m.effort, mode: m.mode, config: m.config };
    case "session.cancel":
      return { op: m.op, sessionId, mid, drop: m.drop };
    case "session.unqueue":
      return { op: m.op, sessionId, mid, promptId: m.promptId };
    default:
      return m satisfies never;
  }
}

/**
 * What a person did in a chat (a message, Stop, an answer, a setting) that its machine's agent has not said it has, by
 * `mid`, in order. An agent that wakes may dial twice in a moment, and what went out on the first link reached nobody:
 * the chat waited for an answer that never came, or a turn ran on after Stop. So the machine's next link gets these again.
 *
 * Every change is in SQL before the caller goes on: a plane restarted in that moment (a deploy) had shown the message
 * in the chat, told the person it was sent, and never sent it again.
 */
export class Unheard<Link> extends Map<string, UnheardMessage<Link>> {
  constructor(private readonly sql: SqlDb) {
    super();
    sql.exec("CREATE TABLE IF NOT EXISTS unheard (n INTEGER PRIMARY KEY AUTOINCREMENT, mid TEXT NOT NULL UNIQUE, json TEXT NOT NULL)");
    for (const { mid, json } of sql.all<{ mid: string; json: string }>("SELECT mid, json FROM unheard ORDER BY n")) {
      const p = JSON.parse(json) as Omit<UnheardMessage<Link>, "on">;
      const old = Date.now() - p.at > UNHEARD_KEEP_MS;
      const msg = old ? undefined : p.msg.op === "session.prompt" ? this.written(p.threadId, mid, p.msg) : p.msg;
      if (msg) super.set(mid, { ...p, msg, on: null });
      else sql.run("DELETE FROM unheard WHERE mid = ?", mid);
    }
  }

  override set(mid: string, p: UnheardMessage<Link>) {
    const { on: _on, msg: whole, ...rest } = p;
    const msg = kept(whole);
    if (msg) this.sql.run("INSERT INTO unheard (mid, json) VALUES (?, ?) ON CONFLICT (mid) DO UPDATE SET json = excluded.json", mid, JSON.stringify({ ...rest, msg }));
    return super.set(mid, p);
  }

  override delete(mid: string) {
    if (!super.delete(mid)) return false;
    this.sql.run("DELETE FROM unheard WHERE mid = ?", mid);
    return true;
  }

  /** The prompt with its words and files, as its chat has them. Undefined when the chat does not. */
  private written(threadId: string, id: string, msg: Extract<NamedMessage, { op: "session.prompt" }>): NamedMessage | undefined {
    const row = this.sql.get<{ ev: string }>(
      "SELECT ev FROM events WHERE thread_id = ? AND json_extract(ev, '$.t') = 'user' AND json_extract(ev, '$.id') = ?",
      threadId,
      id,
    );
    if (!row) return undefined;
    const { text, content } = JSON.parse(row.ev) as { text: string; content?: PromptPart[] };
    return { ...msg, text, content };
  }
}
