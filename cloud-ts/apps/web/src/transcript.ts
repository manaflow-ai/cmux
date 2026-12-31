import type { PromptPart, QuestionField, QueuedPrompt, SlashCommand, StoredEvent, ThreadInfo } from "@cloud-ts/protocol";
import { type FileDiff, looksLikeDiff, parseUnifiedDiff } from "./diff.ts";

// The chat view's model: a thread's event log folded into the items a person sees. Pure and
// incremental: `apply` takes one event and touches only the last item (or the tool it updates),
// so a token stream costs one object per delta and React re-renders one block.
//
// Events are the wire's ChatEvent union (packages/protocol/src/index.ts), read leniently so an
// older or newer server does not break the view: a tool's diffs come from its `content` (or
// the older `diffs`/`detail`), a `question` is a form of `fields`, `resolved` closes a
// permission or question card, `queue` lists the prompts waiting behind the running turn and
// `turn_start` says which prompt a turn is for, `tool_output` is the terminal output of a tool
// call as it runs, `commands` is the harness's slash-command list (the composer offers it) and
// `resumed` says the agent was restarted. Events with nothing to show here (`config` and
// `usage`: the thread record carries those) and unknown ones are skipped.

export type Attachment = { name: string; text?: string; url?: string; mime?: string };
export type PlanEntry = { content: string; status: "pending" | "in_progress" | "completed"; priority?: string };
export type ToolStatus = "pending" | "running" | "done" | "failed";
export type Option = { id: string; label: string; description?: string };

export type Item =
  // `q`: the prompt is in the server's queue ("queued"), or left it without a turn of its own
  // yet ("left": dropped, or about to start). Either way it is not in the timeline; the queue
  // strip shows the queued ones, and `turn_start` puts it where its turn begins.
  | { k: "user"; key: string; ts: number; text: string; attachments: Attachment[]; pending?: boolean; unconfirmed?: boolean; id?: string; q?: "queued" | "left" }
  | { k: "text"; key: string; text: string }
  | { k: "thinking"; key: string; text: string }
  // `term`: the terminal output of the call so far (`tool_output` deltas); `exit`: its exit code.
  | { k: "tool"; key: string; id: string; title: string; status: ToolStatus; kind?: string; input?: string; output?: string; term?: string; exit?: number | null; diffs: FileDiff[] }
  | { k: "plan"; key: string; entries: PlanEntry[] }
  // `input` and `diffs`: what the tool call would do, when the harness says.
  | { k: "permission"; key: string; id: string; title: string; options: Option[]; answered?: string; stale: boolean; input?: string; diffs?: FileDiff[] }
  // `outcome`: accept, decline or cancel once answered (here, or by a `resolved` event).
  | { k: "question"; key: string; id: string; message: string; fields: QuestionField[]; url?: string; outcome?: string; values?: Record<string, unknown>; stale: boolean }
  | { k: "attachment"; key: string; file: Attachment }
  | { k: "error"; key: string; message: string }
  | { k: "note"; key: string; text: string }
  | { k: "stop"; key: string; stop: string };

export type Transcript = {
  items: Item[];
  lastSeq: number;
  /** A turn is running (from status events), independent of ThreadInfo which arrives separately. */
  working: boolean;
  /** Index of the tool item per tool-call id, and of this turn's plan. */
  tools: Map<string, number>;
  plan: number;
  /** Pending row key -> server prompt ID, until the agent starts it or owns it in its queue. */
  awaiting: Map<string, string | undefined>;
  activeTurn?: string;
  /** First possible card of this turn, even when the machine omits prompt IDs. */
  turnFrom?: number;
  promptReceipts?: true;
  /** Older machines may omit both turn IDs. Only a sole receipt received
   * while idle can own such a pair. null means another user also sent. */
  candidate?: string | null;
  anonymousStart?: string;
  /** The prompts waiting behind the running turn, from the latest `queue` event. */
  queue: QueuedPrompt[];
  /** The harness's slash commands, from the latest `commands` event. */
  commands: SlashCommand[];
};

export function emptyTranscript(): Transcript {
  return { items: [], lastSeq: 0, working: false, tools: new Map(), plan: -1, awaiting: new Map(), queue: [], commands: [] };
}

type Loose = { t: string } & Record<string, unknown>;
const str = (v: unknown): string | undefined => (typeof v === "string" && v ? v : undefined);

const ATTACH_RE = /<attachment name="([^"]*)">\n([\s\S]*?)\n<\/attachment>\n?/g;

/** Text files ride in the prompt as tagged blocks; this is the one place that writes and reads them. */
export function withAttachments(text: string, files: Attachment[]): string {
  if (!files.length) return text;
  return `${files.map((f) => `<attachment name="${f.name.replace(/"/g, "'")}">\n${f.text ?? ""}\n</attachment>`).join("\n")}\n\n${text}`;
}

export function splitAttachments(raw: string): { text: string; attachments: Attachment[] } {
  const attachments: Attachment[] = [];
  const text = raw.replace(ATTACH_RE, (_m, name: string, body: string) => {
    attachments.push({ name, text: body });
    return "";
  });
  return { text: text.trim(), attachments };
}

function toolStatus(v: unknown): ToolStatus {
  return v === "running" || v === "done" || v === "failed" ? v : "pending";
}

function toDiffs(ev: Loose): { diffs: FileDiff[]; output?: string } {
  const diffs: FileDiff[] = [];
  const raw = Array.isArray(ev.diffs) ? ev.diffs : ev.diff ? [ev.diff] : [];
  for (const d of raw as Record<string, unknown>[]) {
    if (typeof d === "string") diffs.push(...parseUnifiedDiff(d));
    else if (d && typeof d === "object") diffs.push({ path: String(d.path ?? ""), oldText: str(d.oldText) ?? "", newText: str(d.newText) ?? "" });
  }
  let output = shown(ev.output);
  // The wire's shape: `content` parts in order (ToolContent).
  for (const c of (Array.isArray(ev.content) ? ev.content : []) as Record<string, unknown>[]) {
    if (c?.type === "diff") diffs.push({ path: String(c.path ?? ""), oldText: str(c.oldText) ?? "", newText: str(c.newText) ?? "" });
    else if (c?.type === "text" && str(c.text)) output = output ? `${output}\n${c.text}` : str(c.text);
  }
  const detail = str(ev.detail);
  if (detail) {
    if (looksLikeDiff(detail)) diffs.push(...parseUnifiedDiff(detail));
    else output = output ? `${output}\n${detail}` : detail;
  }
  return { diffs, output };
}

const exitOf = (ev: Loose): number | null | undefined => (ev.exit && typeof ev.exit === "object" ? ((ev.exit as { code?: number | null }).code ?? null) : undefined);

/** A tool's input or output: text as it is, anything else as JSON. */
const shown = (v: unknown): string | undefined => (typeof v === "string" ? v || undefined : v == null ? undefined : JSON.stringify(v, null, 2));

/** Terminal bytes as plain text: colour and cursor sequences removed, carriage returns folded. */
export function plainTerminal(s: string): string {
  return s
    .replace(/\x1b\[[0-9;?]*[ -/]*[@-~]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1b[@-Z\\-_]/g, "")
    .replace(/\r\n/g, "\n")
    .replace(/[^\n]*\r(?!\n)/g, "");
}

const MAX_TERM_CHARS = 200_000;

/** The images and files of a prompt (PromptPart), as attachments. */
export function partsOf(content: unknown): Attachment[] {
  const out: Attachment[] = [];
  for (const p of (Array.isArray(content) ? content : []) as Record<string, unknown>[]) {
    if (p?.type === "image") out.push({ name: str(p.uri)?.split("/").pop() ?? "image", url: `data:${p.mimeType};base64,${p.data}`, mime: str(p.mimeType) });
    else if (p?.type === "file") {
      const mime = str(p.mimeType);
      // A binary file can be opened again from its bytes; a text file shows inline.
      out.push({ name: String(p.name ?? "file"), text: str(p.text), mime, ...(str(p.data) ? { url: `data:${mime ?? "application/octet-stream"};base64,${p.data}` } : {}) });
    }
  }
  return out;
}

const FIELD_KINDS = ["select", "multiselect", "text", "boolean", "number"];

function questionFields(v: unknown): QuestionField[] {
  return ((Array.isArray(v) ? v : []) as Record<string, unknown>[])
    .filter((f) => f && typeof f.key === "string")
    .map((f) => ({
      key: f.key as string,
      title: str(f.title),
      description: str(f.description),
      kind: (FIELD_KINDS.includes(f.kind as string) ? f.kind : "text") as QuestionField["kind"],
      options: Array.isArray(f.options)
        ? (f.options as Record<string, unknown>[]).map((o) => ({ value: String(o.value ?? ""), label: String(o.label ?? o.value ?? ""), description: str(o.description) }))
        : undefined,
      required: f.required === true,
    }));
}

/** Folds one stored event into the transcript, in place. Returns false when nothing changed. */
export function apply(t: Transcript, e: StoredEvent): boolean {
  if (e.seq <= t.lastSeq) return false;
  t.lastSeq = e.seq;
  const ev = e.ev as unknown as Loose;
  const items = t.items;
  const last = items[items.length - 1];
  const key = `e${e.seq}`;
  switch (ev.t) {
    case "user": {
      const { text, attachments } = splitAttachments(String(ev.text ?? ""));
      attachments.push(...partsOf(ev.content));
      const raw = String(ev.text ?? "");
      const id = str(ev.id);
      // Only the initial create request lacks a submission key. A second tab may
      // send even identical text while this tab's write never reaches Control.
      const submission = str(ev.submissionId);
      const pendingKey = submission ? `send:${submission}` : `create:${raw}`;
      const at = items.findIndex((i) => i.k === "user" && i.pending && i.key === pendingKey);
      const own = submission && id && t.awaiting.has(pendingKey);
      if (t.candidate !== undefined) t.candidate = null;
      else if (!t.working) t.candidate = own ? id : null;
      if (own) {
        // A steer accepted into the running turn has no separate start or end.
        if (ev.steer && t.working) t.awaiting.delete(pendingKey);
        else t.awaiting.set(pendingKey, id);
      }
      const item: Item = { k: "user", key, ts: e.ts, text, attachments, ...(id ? { id } : {}) };
      if (at >= 0) items[at] = { ...item, key: items[at]!.key };
      else items.push(item);
      t.plan = -1;
      return true;
    }
    case "text":
    case "thinking": {
      const text = String(ev.text ?? "");
      if (!text) return false;
      // A prompt queued mid-stream is not in the timeline, so it does not split the block.
      let at = items.length - 1;
      for (let it = items[at]; it?.k === "user" && it.q; it = items[at]) at--;
      const prev = items[at];
      if (prev && prev.k === ev.t) items[at] = { ...prev, text: prev.text + text };
      else items.push({ k: ev.t, key, text });
      return true;
    }
    case "tool": {
      const id = String(ev.id ?? key);
      const { diffs, output } = toDiffs(ev);
      const at = t.tools.get(id);
      const prev = at === undefined ? undefined : items[at];
      if (prev && prev.k === "tool") {
        items[at!] = {
          ...prev,
          title: str(ev.title) ?? prev.title,
          status: toolStatus(ev.status),
          kind: str(ev.kind) ?? prev.kind,
          input: shown(ev.input) ?? prev.input,
          output: output ?? prev.output,
          exit: exitOf(ev) ?? prev.exit,
          diffs: diffs.length ? diffs : prev.diffs,
        };
      } else {
        t.tools.set(id, items.length);
        items.push({ k: "tool", key, id, title: str(ev.title) ?? "Tool", status: toolStatus(ev.status), kind: str(ev.kind), input: shown(ev.input), output, exit: exitOf(ev), diffs });
      }
      return true;
    }
    case "tool_output": {
      const at = t.tools.get(String(ev.id ?? ""));
      const prev = at === undefined ? undefined : items[at];
      const data = plainTerminal(String(ev.data ?? ""));
      if (!prev || prev.k !== "tool" || !data) return false;
      items[at!] = { ...prev, term: ((prev.term ?? "") + data).slice(-MAX_TERM_CHARS) };
      return true;
    }
    case "commands":
      t.commands = ((Array.isArray(ev.commands) ? ev.commands : []) as Record<string, unknown>[])
        .filter((c) => c && typeof c.name === "string")
        .map((c) => ({ name: c.name as string, description: str(c.description), hint: str(c.hint) }));
      return true;
    case "resumed":
      // "resume" and "load" kept the conversation: nothing a reader needs to know.
      if (ev.how !== "new") return false;
      items.push({ k: "note", key, text: `The agent was restarted and lost its memory of this conversation${str(ev.reason) ? ` (${ev.reason})` : ""}.` });
      return true;
    case "plan": {
      const entries: PlanEntry[] = (Array.isArray(ev.entries) ? ev.entries : []).map((p: Record<string, unknown>) => ({
        content: String(p.content ?? ""),
        status: p.status === "completed" ? "completed" : p.status === "in_progress" ? "in_progress" : "pending",
        priority: str(p.priority),
      }));
      const prev = t.plan >= 0 ? items[t.plan] : undefined;
      if (prev && prev.k === "plan") items[t.plan] = { ...prev, entries };
      else {
        t.plan = items.length;
        items.push({ k: "plan", key, entries });
      }
      return true;
    }
    case "permission": {
      const options = (Array.isArray(ev.options) ? ev.options : []).map((o: Record<string, unknown>) => ({
        id: String(o.id ?? ""),
        label: String(o.label ?? o.id ?? ""),
        description: str(o.description),
      }));
      const tool = (ev.tool && typeof ev.tool === "object" ? ev.tool : {}) as Loose;
      const detail = toDiffs(tool);
      items.push({ k: "permission", key, id: String(ev.id ?? key), title: str(ev.title) ?? "Permission", options, stale: false, input: shown(tool.input), diffs: detail.diffs });
      return true;
    }
    case "question":
      items.push({ k: "question", key, id: String(ev.id ?? key), message: str(ev.message) ?? "", fields: questionFields(ev.fields), url: str(ev.url), stale: false });
      return true;
    case "resolved": {
      // The card was answered (from any client) or cancelled.
      const at = items.findIndex((i) => (i.k === "permission" || i.k === "question") && i.id === ev.id);
      const prev = items[at];
      const outcome = str(ev.outcome) ?? "cancelled";
      if (prev?.k === "permission") items[at] = { ...prev, answered: outcome === "cancelled" ? prev.answered : outcome, stale: true };
      else if (prev?.k === "question") {
        const values = ev.content && typeof ev.content === "object" ? (ev.content as Record<string, unknown>) : prev.values;
        items[at] = { ...prev, outcome, values, stale: true };
      } else return false;
      return true;
    }
    case "queue": {
      const queue: QueuedPrompt[] = ((Array.isArray(ev.items) ? ev.items : []) as Record<string, unknown>[]).map((p) => ({ id: String(p.id ?? ""), text: String(p.text ?? "") }));
      const ids = new Set(queue.map((p) => p.id));
      const left = new Set(Array.isArray(ev.leftIds) ? ev.leftIds : []);
      items.forEach((it, i) => {
        if (it.k !== "user" || !it.id) return;
        const q = ids.has(it.id) ? "queued" : it.q === "queued" || left.has(it.id) ? "left" : it.q;
        if (q !== it.q) items[i] = { ...it, q };
      });
      // Once queued, the queue strip owns the prompt. Removing it produces
      // a new queue event, never a turn_end for the removed prompt.
      for (const [key, id] of t.awaiting) if (id && (ids.has(id) || left.has(id))) t.awaiting.delete(key);
      t.queue = queue;
      return true;
    }
    case "turn_start": {
      t.activeTurn = str(ev.id);
      t.turnFrom = items.length;
      t.anonymousStart = !t.activeTurn && t.candidate ? t.candidate : undefined;
      t.candidate = undefined;
      t.working = true;
      for (const [key, id] of t.awaiting) if (id && id === ev.id) t.awaiting.delete(key);
      // A prompt that waited in the queue is shown where its turn begins, not where it was sent.
      const at = ev.id ? items.findIndex((i) => i.k === "user" && i.id === ev.id) : -1;
      const it = items[at];
      if (!it || it.k !== "user" || !it.q) return true;
      const moved = { ...it };
      delete moved.q;
      items.splice(at, 1);
      for (const [id, i] of t.tools) if (i > at) t.tools.set(id, i - 1);
      items.push(moved);
      t.plan = -1;
      t.queue = t.queue.filter((p) => p.id !== it.id);
      return true;
    }
    case "attachment":
      items.push({ k: "attachment", key, file: { name: String(ev.name ?? "file"), text: str(ev.text), url: str(ev.url), mime: str(ev.mime) } });
      return true;
    case "status": {
      const working = ev.status === "working";
      // A failed session restore ends before any waiting prompt gets a turn.
      // Only release receipts already in this log. A missing write is still unconfirmed.
      const waiting = t.awaiting.size;
      if (ev.status === "error") {
        for (const [key, id] of t.awaiting) if (id) t.awaiting.delete(key);
      }
      if (!working) {
        t.activeTurn = t.anonymousStart = t.candidate = undefined;
        t.turnFrom = undefined;
      }
      if (working === t.working && waiting === t.awaiting.size) return false;
      t.working = working;
      return true;
    }
    case "turn_end": {
      const owner = t.activeTurn ?? t.anonymousStart;
      const from = t.turnFrom;
      // A named end can stand alone, but cannot take over an unrelated or unknown turn.
      if (ev.id && (owner || from !== undefined) && ev.id !== owner) return false;
      const ended = str(ev.id) ?? t.anonymousStart;
      t.activeTurn = t.anonymousStart = t.candidate = undefined;
      t.turnFrom = undefined;
      for (const [key, id] of t.awaiting) if (id && id === ended) t.awaiting.delete(key);
      // A queue or steer can put more user rows after the turn's cards.
      // Only fall back to the prompt boundary for older caches or a missing start.
      for (let i = items.length - 1; i >= (from ?? 0); i--) {
        const it = items[i]!;
        if (from === undefined && it.k === "user" && !it.q && !it.pending && (!owner || !it.id || it.id === owner)) break;
        if ((it.k === "permission" || it.k === "question") && !it.stale) items[i] = { ...it, stale: true };
        if (it.k === "tool" && (it.status === "pending" || it.status === "running")) items[i] = { ...it, status: ev.stop === "end_turn" ? "done" : "failed" };
      }
      t.working = false;
      const stop = String(ev.stop ?? "");
      if (stop && stop !== "end_turn") items.push({ k: "stop", key, stop });
      return true;
    }
    case "error":
      items.push({ k: "error", key, message: String(ev.message ?? "Error") });
      return true;
    default:
      return false;
  }
}

/** The replay did not confirm this browser's write. Keep the row for a late
 * receipt without assigning it another device's turn or sending it again. */
export function markUnconfirmed(t: Transcript) {
  if (!t.awaiting.size) return;
  t.items.forEach((item, i) => {
    if (item.k === "user" && item.pending && t.awaiting.has(item.key))
      t.items[i] = { ...item, unconfirmed: true };
  });
}

export function applyAll(t: Transcript, events: StoredEvent[]): boolean {
  let changed = false;
  for (const e of events) changed = apply(t, e) || changed;
  return changed;
}

/** A message shown before the server has stored it; the stored `user` event takes its place. */
export function addPending(t: Transcript, raw: string, content?: PromptPart[], submissionId?: string) {
  const { text, attachments } = splitAttachments(raw);
  attachments.push(...partsOf(content));
  const key = submissionId ? `send:${submissionId}` : `create:${raw}`;
  if (submissionId) t.awaiting.set(key, undefined);
  t.items.push({ k: "user", key, ts: Date.now(), text, attachments, pending: true });
}

export function markAnswered(t: Transcript, id: string, optionId: string) {
  const at = t.items.findIndex((i) => i.k === "permission" && i.id === id);
  const prev = t.items[at];
  if (prev && prev.k === "permission") t.items[at] = { ...prev, answered: optionId };
}

export function markQuestion(t: Transcript, id: string, outcome: string, values?: Record<string, unknown>) {
  const at = t.items.findIndex((i) => i.k === "question" && i.id === id);
  const prev = t.items[at];
  if (prev && prev.k === "question") t.items[at] = { ...prev, outcome, values };
}

/** Rebuilds the indexes after a transcript comes back from the cache. */
export function revive(items: Item[], lastSeq: number): Transcript {
  const t = emptyTranscript();
  t.items = items.filter((i) => !(i.k === "user" && i.pending));
  t.lastSeq = lastSeq;
  t.items.forEach((it, i) => {
    if (it.k === "tool") t.tools.set(it.id, i);
    if (it.k === "user") t.plan = -1;
    if (it.k === "plan") t.plan = i;
    if (it.k === "user" && it.q === "queued" && it.id) t.queue.push({ id: it.id, text: it.text });
  });
  return t;
}

// ---------- startup progress ----------

export type StartStep = { id: string; label: string; state: "done" | "active" | "todo"; ms?: number };

const PATHS: Record<string, string> = { pool: "warm spare", warm: "running machine", resume: "resumed machine", cold: "new machine" };

/** The start path as steps, from the thread's marks. Shown until the first answer arrives. */
export function startSteps(thread: Pick<ThreadInfo, "marks" | "status" | "machineId">, created: boolean): StartStep[] {
  const m = thread.marks;
  const steps: [string, string, number | undefined][] = [
    ["thread", "Thread created", created ? (m.received ?? 0) : undefined],
    ["machine", m.path ? `Machine claimed (${PATHS[m.path] ?? m.path})` : "Finding a machine", m.machine_claimed],
    ["link", "Machine ready", m.machine_ready],
    ["agent", "Agent started", m.session_ready ?? (m.first_text !== undefined ? m.first_text : undefined)],
    ["answer", "First answer", m.first_text ?? m.turn_end],
  ];
  let active = thread.status !== "error";
  return steps.map(([id, label, ms]) => {
    if (ms !== undefined) return { id, label, state: "done" as const, ms };
    const state = active ? ("active" as const) : ("todo" as const);
    active = false;
    return { id, label, state };
  });
}

export function isStarting(thread: Pick<ThreadInfo, "marks" | "status">): boolean {
  return thread.status === "starting" && thread.marks.first_text === undefined && thread.marks.turn_end === undefined;
}
