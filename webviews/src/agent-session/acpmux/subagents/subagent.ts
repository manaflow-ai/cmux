// A subagent as the pane models it and the kind of its transcript row: a leaf apart from
// subagentFold.ts (the fold, which reads direct.ts), so model.ts names a subagent without loading it.
import { compareLocale } from "../../../ui/compareLocale";
import type { AcpmuxBackgroundReaction } from "../model";
import type { RetryState } from "./retryState";
import type { WorkflowAgent, WorkflowPhase } from "./workflowAgents";

/// The transcript row of a batch of subagents (SubagentGroup.tsx).
export const SUBAGENTS = "subagents";

/// One subagent, from the model acpmux records in each update's `_meta.acpmux`
/// (cmux-tui/crates/acpmux/src/subagents.rs): native ACP subagent sessions and Codex's
/// collaboration calls alike.
export type Subagent = {
  id: string;
  /// The subagent that spawned it, or null for the session's own.
  parent: string | null;
  name: string;
  task?: string;
  /// The kind of agent it is, when the harness names one (Claude's subagent_type: Explore,
  /// general-purpose, a user agent).
  kind?: string;
  /// `running`, `completed`, `failed`, `cancelled` or `disconnected`.
  state: string;
  startedAt: number;
  endedAt?: number;
  /// The title of its latest tool call, or what the harness says it does now (Claude's progress
  /// summary or last tool; a workflow's current step).
  action?: string;
  /// `action` is a shell call's title, the command as typed (its call's ACP kind is `execute`).
  actionShell?: boolean;
  /// The ACP kind of that call (`read`, `edit`, `execute`, `fetch`, `think`, `other`; acpmux's
  /// `tool_kind`): the composer hat says it as one bounded word, never the call (hatStep.ts).
  actionKind?: string;
  /// Tokens it has used and tool calls it has made so far (Claude's task progress).
  tokens?: number;
  toolUses?: number;
  /// A Claude workflow's agents: how many returned of how many started, and how many failed or wait
  /// for a slot when any do.
  agents?: { done: number; started: number; failed?: number; queued?: number };
  /// A Claude workflow's run (`wf_…`), which a resume of it names again; its phases and its agents
  /// by index (workflowAgents.ts), from acpmux's `workflow-agents-v1` updates.
  runId?: string;
  /// What a resume of it names again (`Workflow({scriptPath, resumeFromRunId, args})`): the script
  /// path Claude Code returned and the call's args, when acpmux sent them (its launch).
  scriptPath?: string;
  args?: unknown;
  phases?: WorkflowPhase[];
  workflowAgents?: ReadonlyMap<number, WorkflowAgent>;
  /// A Claude workflow Claude Code paused: its agents stopped, and a resume by `runId` runs it again.
  paused?: boolean;
  /// Monotonic event sequence for progress, including usage-only workflow updates.
  progressVersion?: number;
  /// The harness runs it in the background: it outlives its turn's stop.
  background?: boolean;
  /// The chat's reaction to its end, when acpmux weighed it (direct.ts `attachReaction`): its done
  /// line marks a result the person has not seen, and its tooltip carries the reply.
  reaction?: AcpmuxBackgroundReaction;
  /// What it was asked, as the harness got it (Claude's Agent `prompt`): Restart sends it again.
  prompt?: string;
  /// Why a stopped (`cancelled`) one stopped, when this pane knows (``SubagentStops``); none
  /// when it does not.
  stopReason?: SubagentStopReason;
  /// The id Claude Code's Agent call answered with (`agentId: …`), which a SendMessage to it
  /// names (conversation/agentNames.ts).
  agentId?: string;
  /// Where the harness says it works, from the call that started it: Claude's Agent call asked for
  /// a worktree of its own (`isolation: "worktree"`), the folder that call named (`cwd`), and the
  /// worktree and branch its result reports (`worktreePath:`, `worktreeBranch:`). Session Info's
  /// Environment for the subagent reads them (session-info/subagentScope.ts).
  isolated?: boolean;
  cwd?: string;
  /// The model its spawning call asked for (Claude's Agent `model`, never `inherit`): what it runs
  /// on, fixed at its start. None: it runs on its definition's model or the chat's.
  spawnModel?: string;
  worktree?: { path: string; branch?: string };
  /// An acpmux child session explicitly recorded for a shell call: the protocol supplies its
  /// harness, model and effort. Command text and stdout never establish session identity.
  /// It has no `prompt`: Restart and Stop are a Claude subagent's.
  harness?: string;
  model?: string;
  effort?: string;
  /// The permission mode reported when the subagent was spawned.
  permissionMode?: string;
  command?: string;
  session?: string;
  host?: string;
  result?: string;
  lastMessage?: string;
  /// The acpmux sub-session it is (`acpmux run --parent`), by id: Open chat opens it, and its
  /// records (``reduceChild``) say its state and reply.
  child?: string;
  /// The acpmux session that started this sub-session. This is session lineage, not pane nesting;
  /// direct children keep `parent: null` so retry and automatic pane opening still apply.
  startedBySession?: string;
  /// acpmux's retry while one waits, whether acpmux can retry it, and the retry it gave up on
  /// (retryState.ts).
  retry?: RetryState;
  retryable?: boolean;
  retriedOut?: RetryState;
  /// acpmux can start this stopped (or lost) subagent again from its transcript and brief, the
  /// run a Resume started that continues it (its old id), and the run that continues this one
  /// (resumeState.ts).
  resumable?: boolean;
  resumes?: string;
  resumedBy?: string;
  /// Why it failed, as acpmux recorded it (`error`): its end line says it.
  error?: string;
  /// When it last did anything (a line of its own, a call, new tokens) while none of its calls is
  /// open; none while one is. A running one quiet past ``IDLE_AFTER_MS`` has stopped and waits on
  /// work of its own in the background, and reads Idle, not Running (summary/SubagentStatusList.tsx
  /// ``subagentStatus``). Leo, 2026-11-02, on rows running for two hours: "but what's going on with these?"
  quietSince?: number;
  /// Its start came before what this fold read: it was first met through its progress or its end
  /// (a page, a lag's re-read or a reconnect that began after its spawn). It draws no "started
  /// working" line (runningTray.ts `startedLine`): it did not start there. Leo, 2026-11-22, on a
  /// row of eleven empty name pills that flickered in and out over a running turn: "ENTIRE THING
  /// blanked and shifted".
  startUnseen?: true;
  /// No record said when it started: a spawn replayed from history (a resumed Codex thread lists
  /// its old agents, spawn and end a few ms apart, with no times) or one first met through a
  /// record with neither `startedAt` nor `elapsedMs`. `startedAt` is then only when this fold first
  /// read it, so its time is unknown and no line, card or panel shows one: never a "0s" for a
  /// subagent that ran for minutes (cmux#65887). A later record that says its start clears it.
  startUnknown?: true;
  /// Replies this subagent sent back to its parent (rendered chronologically inside the parent turn's Worked for).
  replies?: readonly SubagentReply[];
};

/// Why a subagent was stopped: the person stopped it (Stop on the turn, or on the subagent), or a
/// prompt sent with Send now interrupted its turn.
/// One reply a subagent sent back to its parent mid-turn (e.g. Antigravity `send_message` targeting parent).
export type SubagentReply = {
  id: string;
  at: number;
  text: string;
};

/// Merges parent-targeted replies from acpmux metadata into `existing`, preserving earlier rounds
/// across wakeups and deduping by reply id.
export function mergeSubagentReplies(
  existing: readonly SubagentReply[] | undefined,
  raw: unknown,
  fallbackAt: number,
): readonly SubagentReply[] | undefined {
  if (!Array.isArray(raw) || raw.length === 0) return existing;
  const byId = new Map<string, SubagentReply>();
  if (existing) {
    for (let i = 0; i < existing.length; i += 1) {
      const entry = existing[i]!;
      byId.set(entry.id, entry);
    }
  }
  let changed = false;
  for (let i = 0; i < raw.length; i += 1) {
    const item = raw[i];
    if (!item || typeof item !== "object") continue;
    const rec = item as Record<string, unknown>;
    const id = typeof rec.id === "string" ? rec.id.trim() : "";
    if (!id) continue;
    const rawText = typeof rec.text === "string" ? unwrapTruncatedJsonString(rec.text).trim() : "";
    if (!rawText) continue;
    const at = typeof rec.at === "number" && Number.isFinite(rec.at) && rec.at > 0 ? rec.at : fallbackAt;
    const prev = byId.get(id);
    if (!prev || prev.text !== rawText || prev.at !== at) {
      byId.set(id, { id, at, text: rawText });
      changed = true;
    }
  }
  if (!changed) return existing;
  return [...byId.values()].sort((a, b) => a.at - b.at || compareLocale(a.id, b.id));
}

export type SubagentStopReason = "user" | "sendNow";

const TRUNCATED_MARKER = /(\r?\n)?(<truncated \d+ bytes>)$/;

function readHex4(body: string, start: number): number | "eof" | "invalid" {
  if (start + 4 > body.length) return "eof";
  let value = 0;
  for (let i = 0; i < 4; i += 1) {
    const code = body.charCodeAt(start + i);
    const digit =
      code >= 48 && code <= 57
        ? code - 48
        : code >= 65 && code <= 70
          ? code - 55
          : code >= 97 && code <= 102
            ? code - 87
            : -1;
    if (digit < 0) return "invalid";
    value = (value << 4) | digit;
  }
  return value;
}

/// Retroactively unescapes already-persisted Antigravity tool args / subagent replies whose compact
/// `transcript.jsonl` JSON-quoted string was truncated before its closing `"` (often ending in
/// `\n<truncated N bytes>`). Leaves normal prose starting with a quote (e.g. `"Hello" he said` or
/// `"All tests pass."`) untouched.
export function unwrapTruncatedJsonString(text: string): string {
  if (text.charCodeAt(0) !== 34) return text;
  const rest = text.slice(1);
  const match = rest.endsWith("bytes>") ? TRUNCATED_MARKER.exec(rest) : null;
  const marker = match ? match[2] : undefined;
  const body = match ? rest.slice(0, match.index) : rest;
  // Without an explicit truncation marker, only unescape single-line truncated JSON literals
  // (never multi-line prose that merely begins with a quotation mark).
  if (!marker && (body.includes("\n") || body.includes("\r"))) return text;

  const firstSlash = body.indexOf("\\");
  if (firstSlash === -1) {
    if (body.includes('"')) return text;
    if (!marker) return text;
    if (!body) return marker;
    if (body.endsWith("\n\n")) return `${body}${marker}`;
    if (body.endsWith("\n")) return `${body}\n${marker}`;
    return `${body}\n\n${marker}`;
  }
  let nextQuote = body.indexOf('"');
  if (nextQuote !== -1 && nextQuote < firstSlash) return text;

  let out = firstSlash > 0 ? body.slice(0, firstSlash) : "";
  let i = firstSlash;
  const len = body.length;
  while (i < len) {
    i += 1;
    if (i >= len) break;
    const esc = body.charCodeAt(i);
    if (esc === 34) out += '"';
    else if (esc === 92) out += "\\";
    else if (esc === 47) out += "/";
    else if (esc === 110) out += "\n";
    else if (esc === 114) out += "\r";
    else if (esc === 116) out += "\t";
    else if (esc === 98) out += "\b";
    else if (esc === 102) out += "\f";
    else if (esc === 117) {
      const code = readHex4(body, i + 1);
      if (code === "eof") break;
      if (code === "invalid") return text;
      i += 4;
      if (code >= 0xd800 && code <= 0xdbff) {
        if (body.startsWith("\\u", i + 1)) {
          const low = readHex4(body, i + 3);
          if (low === "eof") break;
          if (low === "invalid") return text;
          if (low >= 0xdc00 && low <= 0xdfff) {
            i += 6;
            out += String.fromCodePoint(0x10000 + ((code - 0xd800) << 10) + (low - 0xdc00));
          } else {
            out += "\uFFFD";
          }
        } else if (i + 1 >= len || (i + 2 === len && body.charCodeAt(i + 1) === 92)) {
          break;
        } else {
          out += "\uFFFD";
        }
      } else if (code >= 0xdc00 && code <= 0xdfff) {
        out += "\uFFFD";
      } else {
        out += String.fromCharCode(code);
      }
    } else {
      return text;
    }
    i += 1;
    if (i >= len) break;
    if (nextQuote !== -1 && nextQuote < i) nextQuote = body.indexOf('"', i);
    const nextSlash = body.indexOf("\\", i);
    if (nextQuote !== -1 && (nextSlash === -1 || nextQuote < nextSlash)) return text;
    if (nextSlash === -1) {
      out += body.slice(i);
      break;
    }
    if (nextSlash > i) out += body.slice(i, nextSlash);
    i = nextSlash;
  }

  if (!marker) return out;
  if (!out) return marker;
  if (out.endsWith("\n\n")) return `${out}${marker}`;
  if (out.endsWith("\n")) return `${out}\n${marker}`;
  return `${out}\n\n${marker}`;
}
