// Session Info for a subagent (Leo, 2026-10-21: "the top right session sidebar summary thing;
// subagent should have its own instance of it like it might have different env worktree context bg
// tasks outputs and diffs etc"). While the pane shows a subagent's own view (its line in a group,
// the tray, or a pane of its own: App.tsx `subagentView`), Session Info lists that subagent's
// things only, read from its own rows (the snapshot's `subagentViews[id]`), never merged with the
// chat's:
//
// - Environment: the chat's machine; the subagent's folder, worktree and branch when the harness
//   reports them (subagentFold.ts: Claude's `isolation: "worktree"`, the `worktreePath:` and
//   `worktreeBranch:` its result names, or the `.claude/worktrees/<name>` its tool calls work in),
//   else the chat's folder and branch, which it shares; then the folders its own tool calls touched.
// - Context: the tokens and tool uses the harness reports for it (a subagent has no window of its
//   own in acpmux's summary).
// - Changes, Outputs and Background tasks: what its own tool calls opened, wrote and started; of the
//   registry's processes, only those its calls started.
// - Subagents: the ones it spawned, nested ones included.
// Connectors, Servers' Save and the chats the chat started stay on the chat's own panel.
//
// A chat the agent started with cmux-subsessions (`start_session`) is an acpmux session of its own:
// opened, it is its own chat, and Session Info is already its own.
import type { Translate } from "../i18n";
import type { AcpmuxRow, AcpmuxSnapshot } from "../model";
import { isRawId } from "../sessionList";
import type { Subagent } from "../subagents/subagentFold";
import type { SummaryBackgroundTask } from "../summary/sessionSummary";
import type { SessionInfoProcess } from "./processes";

type Summary = NonNullable<AcpmuxSnapshot["summary"]>;

/// The subagent Session Info is scoped to, as App.tsx hands it over.
export type SubagentScope = {
  agent: Subagent;
  /// Its own rows (the snapshot's `subagentViews[id]`): its replies, thoughts and tool calls.
  rows: readonly AcpmuxRow[];
  /// What spawned it: the chat's name, or its parent subagent's.
  parent: string;
  /// The subagents it spawned, nested ones included.
  agents: readonly Subagent[];
  /// Shows what spawned it again: its parent subagent's view, or the chat's.
  onBack?: () => void;
};

/// The name of what spawned the subagent, as its back button names it; undefined when there is no
/// readable one (empty, or a raw id).
export function readableParent(parent: string): string | undefined {
  const name = parent.trim();
  return name && !isRawId(name) ? name : undefined;
}

/// The subagent panel's back button: "Back to <parent>", or just "Back" when the parent has no
/// readable name. Never a raw session id (Leo, 2026-11-02: a "Back to 01a18a35-b1e8-…" title).
export function subagentBackLabel(t: Translate, parent: string): string {
  const name = readableParent(parent);
  return name ? t("sessionInfo.subagent.back", { name }) : t("sessionInfo.subagent.backPlain");
}

/// A Claude Code worktree (`<repo>/.claude/worktrees/<name>`), from any path inside it.
const CLAUDE_WORKTREE = /^(\/.*?\/\.claude\/worktrees\/[^/]+)(?:\/|$)/;
const CLAUDE_WORKTREE_MARKER = "/.claude/worktrees/";

function claudeWorktreeOf(path: string): string | undefined {
  if (path.charCodeAt(0) !== 47) return undefined;
  const marker = path.indexOf(CLAUDE_WORKTREE_MARKER, 1);
  if (marker < 0) return undefined;
  for (let i = 1; i < marker; i++) {
    const c = path.charCodeAt(i);
    if (c === 10 || c === 13 || c === 0x2028 || c === 0x2029) {
      return CLAUDE_WORKTREE.exec(path)?.[1];
    }
  }
  const nameStart = marker + CLAUDE_WORKTREE_MARKER.length;
  if (nameStart >= path.length) return undefined;
  const slash = path.indexOf("/", nameStart);
  if (slash === nameStart) return undefined;
  return slash < 0 ? path : path.slice(0, slash);
}

/// The worktree a subagent's tool calls work in, when they name files inside a Claude Code worktree:
/// a subagent asked for one shows it before its result names it.
export function worktreeOfRows(rows: readonly AcpmuxRow[]): string | undefined {
  for (let i = 0; i < rows.length; i++) {
    const row = rows[i]!;
    if (row.kind !== "activity") continue;
    const items = row.items;
    if (!items) continue;
    for (let j = 0; j < items.length; j++) {
      const tool = items[j]!.tool;
      if (!tool) continue;
      const diffs = tool.diffs;
      if (diffs) {
        for (let k = 0; k < diffs.length; k++) {
          const found = claudeWorktreeOf(diffs[k]!.path);
          if (found) return found;
        }
      }
      const locations = tool.locations;
      if (locations) {
        for (let k = 0; k < locations.length; k++) {
          const found = claudeWorktreeOf(locations[k]!.path);
          if (found) return found;
        }
      }
    }
  }
  return undefined;
}

/// Where the subagent works, as Session Info's Environment reads a summary: the chat's machine,
/// and its own folder, worktree and branch when the harness reports them. One that shares the chat's
/// checkout shares its folder and branch; one in a worktree of its own never shows the chat's
/// branch. No usage and no connectors: those are the chat's.
export function subagentSummary(
  chat: Summary | undefined,
  agent: Subagent,
  rows: readonly AcpmuxRow[],
): Summary | undefined {
  if (!chat) return undefined;
  const base: Summary = {
    sessionId: `${chat.sessionId}:subagent:${agent.id}`,
    ...(chat.host !== undefined ? { host: chat.host } : {}),
    ...(chat.peer !== undefined ? { peer: chat.peer } : {}),
    ...(chat.hostKind !== undefined ? { hostKind: chat.hostKind } : {}),
  };
  // A worktree its calls work in is its own only when the chat is not in that worktree already.
  const seen = worktreeOfRows(rows);
  const chatTree = chat.worktree ?? chat.cwd;
  const shared = seen !== undefined && chatTree !== undefined && (chatTree === seen || chatTree.startsWith(`${seen}/`));
  const worktree = agent.worktree?.path ?? (shared ? undefined : seen);
  if (worktree)
    return {
      ...base,
      // The folder it was given, when that is inside its worktree; else the worktree.
      cwd: agent.cwd && (agent.cwd === worktree || agent.cwd.startsWith(`${worktree}/`)) ? agent.cwd : worktree,
      worktree,
      ...(agent.worktree?.branch ? { branch: agent.worktree.branch } : {}),
    };
  const cwd = agent.cwd ?? chat.cwd;
  // Asked for a worktree it has not reported yet: its folder is the chat's until it does, its branch
  // unknown.
  if (agent.isolated) return { ...base, ...(cwd ? { cwd } : {}) };
  return {
    ...base,
    ...(cwd ? { cwd } : {}),
    ...(chat.branch ? { branch: chat.branch } : {}),
    ...(chat.worktree ? { worktree: chat.worktree } : {}),
  };
}

/// The tool calls in `rows`: a subagent view's, whose processes the registry reads (App.tsx `registryWindow`).
export function callIds(rows: readonly AcpmuxRow[]): Set<string> {
  const ids = new Set<string>();
  for (let i = 0; i < rows.length; i++) {
    const row = rows[i]!;
    if (row.kind !== "activity") continue;
    const items = row.items;
    if (!items) continue;
    for (let j = 0; j < items.length; j++) {
      const tool = items[j]!.tool;
      if (tool) ids.add(tool.id);
    }
  }
  return ids;
}

/// The registry's processes the subagent's own calls started.
export function subagentProcesses(
  processes: readonly SessionInfoProcess[],
  rows: readonly AcpmuxRow[],
): readonly SessionInfoProcess[] {
  const procLen = processes.length;
  if (procLen === 0) return processes;
  let wantedCount = 0;
  let singleId: string | undefined;
  for (let i = 0; i < procLen; i++) {
    const callId = processes[i]!.toolCallId;
    if (callId !== undefined) {
      if (wantedCount === 0) singleId = callId;
      wantedCount += 1;
    }
  }
  if (wantedCount === 0) return [];
  if (wantedCount === 1) {
    for (let i = 0; i < rows.length; i++) {
      const row = rows[i]!;
      if (row.kind !== "activity") continue;
      const items = row.items;
      if (!items) continue;
      for (let j = 0; j < items.length; j++) {
        if (items[j]!.tool?.id === singleId) {
          for (let p = 0; p < procLen; p++) {
            if (processes[p]!.toolCallId === singleId) return [processes[p]!];
          }
        }
      }
    }
    return [];
  }
  if (wantedCount <= 16) {
    const needed = new Set<string>();
    for (let i = 0; i < procLen; i++) {
      const callId = processes[i]!.toolCallId;
      if (callId !== undefined) needed.add(callId);
    }
    const matched = new Set<string>();
    for (let i = 0; i < rows.length && needed.size > 0; i++) {
      const row = rows[i]!;
      if (row.kind !== "activity") continue;
      const items = row.items;
      if (!items) continue;
      for (let j = 0; j < items.length && needed.size > 0; j++) {
        const tool = items[j]!.tool;
        if (tool && needed.delete(tool.id)) matched.add(tool.id);
      }
    }
    if (matched.size === 0) return [];
    const out: SessionInfoProcess[] = [];
    for (let i = 0; i < procLen; i++) {
      const process = processes[i]!;
      if (process.toolCallId !== undefined && matched.has(process.toolCallId)) out.push(process);
    }
    return out;
  }
  const ids = callIds(rows);
  const out: SessionInfoProcess[] = [];
  for (let i = 0; i < procLen; i++) {
    const process = processes[i]!;
    if (process.toolCallId !== undefined && ids.has(process.toolCallId)) out.push(process);
  }
  return out;
}

/// The subagents `id` spawned, at any depth, from every subagent the chat has.
export function descendants(all: Iterable<Subagent>, id: string): Subagent[] {
  const list = Array.isArray(all) ? (all as readonly Subagent[]) : [...all];
  const len = list.length;
  if (len === 0) return [];
  const parentOf = new Map<string, string | null | undefined>();
  for (let i = 0; i < len; i++) {
    const agent = list[i]!;
    parentOf.set(agent.id, agent.parent);
  }
  // 1 = visiting (cycle guard), 2 = under id, 3 = not under id.
  const memo = new Map<string, number>();
  const trail: string[] = [];
  const out: Subagent[] = [];
  for (let i = 0; i < len; i++) {
    const agent = list[i]!;
    let parent = agent.parent;
    if (parent === null || parent === undefined) continue;
    if (parent === id) {
      out.push(agent);
      continue;
    }
    let result = 3;
    trail.length = 0;
    while (parent !== null && parent !== undefined) {
      if (parent === id) {
        result = 2;
        break;
      }
      const state = memo.get(parent);
      if (state !== undefined) {
        result = state === 2 ? 2 : 3;
        break;
      }
      memo.set(parent, 1);
      trail.push(parent);
      parent = parentOf.get(parent) ?? null;
    }
    for (let t = 0; t < trail.length; t++) memo.set(trail[t]!, result);
    if (result === 2) out.push(agent);
  }
  return out;
}

/// The subagent's background commands with how they ended: a subagent's shell ending is noted in
/// the chat's own rows (direct.ts: a `backgroundTask` row, since the call that started it is in the
/// subagent's rows, not the chat's), so a running one looks there for its end.
export function withChatEnds(
  tasks: readonly SummaryBackgroundTask[],
  chatRows: readonly AcpmuxRow[],
): readonly SummaryBackgroundTask[] {
  const taskLen = tasks.length;
  let runningCount = 0;
  let singleRunningIndex = -1;
  for (let i = 0; i < taskLen; i++) {
    if (tasks[i]!.state === "running") {
      runningCount += 1;
      singleRunningIndex = i;
    }
  }
  if (runningCount === 0) return tasks;
  if (runningCount === 1) {
    const runningTask = tasks[singleRunningIndex]!;
    const targetId = runningTask.id;
    let foundState: SummaryBackgroundTask["state"] | undefined;
    for (let i = chatRows.length - 1; i >= 0; i--) {
      const bg = chatRows[i]!.backgroundTask;
      if (bg && bg.toolCallId === targetId) {
        foundState = bg.state;
        break;
      }
    }
    if (!foundState) return tasks;
    const out = tasks.slice();
    out[singleRunningIndex] = { ...runningTask, state: foundState };
    return out;
  }
  const runningIds = new Set<string>();
  for (let i = 0; i < taskLen; i++) {
    const task = tasks[i]!;
    if (task.state === "running") runningIds.add(task.id);
  }
  const ends = new Map<string, SummaryBackgroundTask["state"]>();
  for (let i = 0; i < chatRows.length; i++) {
    const bg = chatRows[i]!.backgroundTask;
    if (bg && runningIds.has(bg.toolCallId)) ends.set(bg.toolCallId, bg.state);
  }
  if (ends.size === 0) return tasks;
  const out: SummaryBackgroundTask[] = [];
  for (let i = 0; i < taskLen; i++) {
    const task = tasks[i]!;
    const state = task.state === "running" ? ends.get(task.id) : undefined;
    out.push(state ? { ...task, state } : task);
  }
  return out;
}

/// The folder whose changes a subagent's edited files open in (the Changes viewer beside the chat,
/// `pane.action` changes): its own worktree when it has one, else its folder, else the chat's.
export function subagentChangesFolder(chat: Summary | undefined, scope: SubagentScope): string | undefined {
  const own = subagentSummary(chat, scope.agent, scope.rows);
  return own?.worktree ?? own?.cwd;
}
