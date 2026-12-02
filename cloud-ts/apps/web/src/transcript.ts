import type { StoredEvent, ThreadInfo } from "@cloud-ts/protocol";
import { type FileDiff, looksLikeDiff, parseUnifiedDiff } from "./diff.ts";

// The chat view's model: a thread's event log folded into the items a person sees. Pure and
// incremental: `apply` takes one event and touches only the last item (or the tool it updates),
// so a token stream costs one object per delta and React re-renders one block.
//
// The wire's ChatEvent union is small today (text, thinking, tool, permission, status, error).
// Richer events from the chat workstream are read leniently here, so the view shows them the
// day the machine agent sends them: a tool's `kind`, `input`, `output`, `diffs`; `plan`;
// `question`; `attachment`. Unknown events are skipped.

export type Attachment = { name: string; text?: string; url?: string; mime?: string };
export type PlanEntry = { content: string; status: "pending" | "in_progress" | "completed"; priority?: string };
export type ToolStatus = "pending" | "running" | "done" | "failed";
export type Option = { id: string; label: string; description?: string };

export type Item =
  | { k: "user"; key: string; ts: number; text: string; attachments: Attachment[]; pending?: boolean }
  | { k: "text"; key: string; text: string }
  | { k: "thinking"; key: string; text: string }
  | { k: "tool"; key: string; id: string; title: string; status: ToolStatus; kind?: string; input?: string; output?: string; diffs: FileDiff[] }
  | { k: "plan"; key: string; entries: PlanEntry[] }
  | { k: "permission"; key: string; id: string; title: string; options: Option[]; question: boolean; answered?: string; stale: boolean }
  | { k: "attachment"; key: string; file: Attachment }
  | { k: "error"; key: string; message: string }
  | { k: "stop"; key: string; stop: string };

export type Transcript = {
  items: Item[];
  lastSeq: number;
  /** A turn is running (from status events), independent of ThreadInfo which arrives separately. */
  working: boolean;
  /** Index of the tool item per tool-call id, and of this turn's plan. */
  tools: Map<string, number>;
  plan: number;
  pendingN: number;
};

export function emptyTranscript(): Transcript {
  return { items: [], lastSeq: 0, working: false, tools: new Map(), plan: -1, pendingN: 0 };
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
  let output = str(ev.output);
  const detail = str(ev.detail);
  if (detail) {
    if (looksLikeDiff(detail)) diffs.push(...parseUnifiedDiff(detail));
    else output = output ? `${output}\n${detail}` : detail;
  }
  return { diffs, output };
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
      const raw = String(ev.text ?? "");
      const at = items.findIndex((i) => i.k === "user" && i.pending && i.key.endsWith(`:${raw}`));
      const item: Item = { k: "user", key, ts: e.ts, text, attachments };
      if (at >= 0) items[at] = { ...item, key: items[at]!.key };
      else items.push(item);
      t.plan = -1;
      return true;
    }
    case "text":
    case "thinking": {
      const text = String(ev.text ?? "");
      if (!text) return false;
      if (last && last.k === ev.t) items[items.length - 1] = { ...last, text: last.text + text };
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
          input: str(ev.input) ?? prev.input,
          output: output ?? prev.output,
          diffs: diffs.length ? diffs : prev.diffs,
        };
      } else {
        t.tools.set(id, items.length);
        items.push({ k: "tool", key, id, title: str(ev.title) ?? "Tool", status: toolStatus(ev.status), kind: str(ev.kind), input: str(ev.input), output, diffs });
      }
      return true;
    }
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
    case "permission":
    case "question": {
      const options = (Array.isArray(ev.options) ? ev.options : []).map((o: Record<string, unknown>) => ({
        id: String(o.id ?? ""),
        label: String(o.label ?? o.id ?? ""),
        description: str(o.description),
      }));
      const title = str(ev.title) ?? str(ev.question) ?? (ev.t === "question" ? "Question" : "Permission");
      items.push({ k: "permission", key, id: String(ev.id ?? key), title, options, question: ev.t === "question", answered: str(ev.answered), stale: false });
      return true;
    }
    case "permission_resolved": {
      const at = items.findIndex((i) => i.k === "permission" && i.id === ev.id);
      const prev = items[at];
      if (!prev || prev.k !== "permission") return false;
      items[at] = { ...prev, answered: str(ev.optionId) ?? prev.answered ?? "", stale: true };
      return true;
    }
    case "attachment":
      items.push({ k: "attachment", key, file: { name: String(ev.name ?? "file"), text: str(ev.text), url: str(ev.url), mime: str(ev.mime) } });
      return true;
    case "status": {
      const working = ev.status === "working";
      if (working === t.working) return false;
      t.working = working;
      return true;
    }
    case "turn_end": {
      // Nothing can still be answered or be running once the turn is over.
      for (let i = items.length - 1; i >= 0; i--) {
        const it = items[i]!;
        if (it.k === "user") break;
        if (it.k === "permission" && !it.stale) items[i] = { ...it, stale: true };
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

export function applyAll(t: Transcript, events: StoredEvent[]): boolean {
  let changed = false;
  for (const e of events) changed = apply(t, e) || changed;
  return changed;
}

/** A message shown before the server has stored it; the stored `user` event takes its place. */
export function addPending(t: Transcript, raw: string) {
  const { text, attachments } = splitAttachments(raw);
  t.items.push({ k: "user", key: `p${++t.pendingN}:${raw}`, ts: Date.now(), text, attachments, pending: true });
}

export function markAnswered(t: Transcript, id: string, optionId: string) {
  const at = t.items.findIndex((i) => i.k === "permission" && i.id === id);
  const prev = t.items[at];
  if (prev && prev.k === "permission") t.items[at] = { ...prev, answered: optionId };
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
