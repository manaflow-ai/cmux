// A Cloud chat's log as acpmux records, so the agent pane's own client folds it and the pane's own
// transcript draws it (CloudTranscript.tsx): one look for a chat on this Mac and one on Cloud.
//
// The Cloud log names no tool call: a `tool` row starts one and the next `result` of its turn ends
// the oldest still open. One log row can need several records, so each row owns STRIDE seqs.
import type { EventRecord } from "../../agent-session/acpmux/direct/records";
import type { StudioRow } from "./state";

const STRIDE = 16;

type OpenTool = { id: string; label: string };
type DiffContent = { type: "diff"; path: string; oldText?: string; newText: string };

const textContent = (text: string) => [{ type: "content", content: { type: "text", text } }];

/** Tools that run a command, by the names Codex, Claude Code and Pi log them under. */
const SHELL = /^(terminal|bash|shell|exec|command)$/i;

function toolKind(label: string): string {
  if (SHELL.test(label)) return "execute";
  if (/^(edit|write|multiedit|notebookedit|editing files)\b/i.test(label)) return "edit";
  if (/^read\b/i.test(label)) return "read";
  if (/^(grep|glob|search|websearch)\b/i.test(label)) return "search";
  if (/^(webfetch|fetch)\b/i.test(label)) return "fetch";
  return "other";
}

/** Old and new text of one file's unified diff; a body with no hunk marks is a new file's text. */
function sides(path: string, body: string): DiffContent {
  const lines = body.replace(/\n$/, "").split("\n");
  if (!lines.some((line) => /^[+-]/.test(line))) return { type: "diff", path, newText: body };
  const before: string[] = [];
  const after: string[] = [];
  let inHunk = !lines.some((line) => line.startsWith("@@"));
  for (const line of lines) {
    if (line.startsWith("@@")) {
      inHunk = true;
      continue;
    }
    if (!inHunk || line.startsWith("\\ No newline")) continue;
    if (line.startsWith("-")) before.push(line.slice(1));
    else if (line.startsWith("+")) after.push(line.slice(1));
    else {
      const same = line.startsWith(" ") ? line.slice(1) : line;
      before.push(same);
      after.push(same);
    }
  }
  return {
    type: "diff",
    path,
    ...(before.length ? { oldText: `${before.join("\n")}\n` } : {}),
    newText: after.length ? `${after.join("\n")}\n` : "",
  };
}

/** The files a `diff` row changed: a git diff names its own, any other is the row's label. */
export function diffFiles(label: string, text: string): DiffContent[] {
  const parts = text.split(/^(?=diff --git )/m).filter((part) => part.startsWith("diff --git "));
  if (!parts.length) return [sides(label, text)];
  return parts.map((part) => sides(/^diff --git a\/.+? b\/(.+)$/m.exec(part)?.[1] ?? label, part));
}

/** Folds log rows into records, in order. A new instance per log: it holds each turn's open tools. */
export class CloudRecords {
  private open = new Map<string, OpenTool[]>();
  private edited = new Set<string>();

  take(rows: readonly StudioRow[]): EventRecord[] {
    return rows.flatMap((row) => this.row(row));
  }

  private row(row: StudioRow): EventRecord[] {
    const out: EventRecord[] = [];
    const add = (dir: "in" | "mux", kind: string, msg: Record<string, unknown>) =>
      out.push({ seq: row.seq * STRIDE + out.length, at: row.at, dir, kind, msg } as EventRecord);
    const update = (kind: string, fields: Record<string, unknown>) =>
      add("in", kind, {
        method: "session/update",
        params: { update: { sessionUpdate: kind, ...fields } },
      });
    const open = this.open.get(row.turn) ?? [];
    this.open.set(row.turn, open);
    const close = (tool: OpenTool, fields: Record<string, unknown> = {}) =>
      update("tool_call_update", { toolCallId: tool.id, status: "completed", ...fields });
    // Codex's file edits and an ACP tool with no output log no result: what follows them says they ended.
    const closeAll = () => {
      for (const tool of open.splice(0, STRIDE - 2)) close(tool);
    };
    switch (row.kind) {
      case "user":
        add("mux", "user_message", { text: row.text, promptId: row.id, turnId: row.turn });
        break;
      case "started":
        add("mux", "turn_started", { turnId: row.turn });
        break;
      case "text":
        closeAll();
        update("agent_message_chunk", { content: { type: "text", text: row.text } });
        break;
      case "tool": {
        const tool = { id: `cloud-tool-${row.seq}`, label: row.label };
        const kind = toolKind(row.label);
        open.push(tool);
        update("tool_call", {
          toolCallId: tool.id,
          kind,
          title: kind === "execute" && row.text ? row.text : row.label || "Tool",
          status: "in_progress",
          ...(kind === "execute" ? { rawInput: { command: row.text } } : row.text ? { rawInput: row.text } : {}),
        });
        break;
      }
      case "result": {
        const named = open.findIndex((tool) => tool.label === row.label);
        const tool = open.splice(Math.max(0, named), 1)[0];
        const status = /^(failed|declined)$/i.test(row.label) ? "failed" : "completed";
        const content = row.text ? { content: textContent(row.text) } : {};
        if (tool) close(tool, { status, ...content });
        else
          update("tool_call", {
            toolCallId: `cloud-tool-${row.seq}`,
            kind: "other",
            title: row.label || "Tool",
            status,
            ...content,
          });
        break;
      }
      case "diff": {
        const review = /^diff --git /m.test(row.text);
        // Codex ends a turn with one diff of everything it already logged file by file.
        if (review && this.edited.has(row.turn)) break;
        this.edited.add(row.turn);
        closeAll();
        const content = diffFiles(row.label, row.text);
        update("tool_call", {
          toolCallId: `cloud-diff-${row.seq}`,
          kind: "edit",
          title: content.length === 1 ? content[0]!.path : row.label,
          status: "completed",
          locations: content.map(({ path }) => ({ path })),
          content,
        });
        break;
      }
      case "question":
      case "approval":
        update("tool_call", {
          toolCallId: `cloud-ask-${row.id}`,
          kind: "other",
          title: row.label || row.text,
          status: "pending",
          ...(row.text ? { content: textContent(row.text) } : {}),
        });
        break;
      case "answer":
        update("tool_call_update", {
          toolCallId: `cloud-ask-${row.id}`,
          status: "completed",
          content: textContent(row.text),
        });
        break;
      case "completed":
      case "cancelled":
      case "failed":
      case "interrupted":
        closeAll();
        this.open.delete(row.turn);
        add("mux", "turn_result", {
          turnId: row.turn,
          status: row.kind === "interrupted" ? "failed" : row.kind,
          ...(row.text ? { errorText: row.text } : {}),
        });
        break;
      case "session":
      case "stopping":
        break;
      default:
        // A plan, a notice, or a kind a newer helper logs: its words, folded with the turn's work.
        if (row.text)
          update("tool_call", {
            toolCallId: `cloud-note-${row.seq}`,
            kind: "think",
            title: row.label || row.text.split("\n", 1)[0],
            status: "completed",
            content: textContent(row.text),
          });
    }
    return out;
  }
}

/** Whether `next` is `before` with rows added at its end, so only those need folding. */
export function extendsLog(before: readonly StudioRow[], next: readonly StudioRow[]): boolean {
  if (!before.length || next.length < before.length) return false;
  const last = before.length - 1;
  const same = (index: number) => next[index]!.seq === before[index]!.seq && next[index]!.kind === before[index]!.kind;
  // A drawn message on its way holds the seq its log row may not get.
  return same(0) && same(last) && next[last]!.id === before[last]!.id;
}
