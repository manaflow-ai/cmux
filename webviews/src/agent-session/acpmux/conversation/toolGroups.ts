// A run of tool calls split into what the transcript draws: consecutive calls of one kind
// under one line ("Ran 3 commands", "Read 4 files", "Edited App.tsx +12 -3"), messages to
// other agents (an `acpmux send` among them) and calls to the cmux-subsessions tools as cards,
// and everything else as its own row.
import { pathKey, type AcpmuxActivity, type AcpmuxRow } from "../model";
import type { Translate } from "../i18n";
import { editedPaths, isBareShellName } from "../toolPaths";
import { toolKind } from "../toolNames";
import { acpmuxMcpSends } from "./acpmuxMcpSends";
import { acpmuxSendCalls, recordedMessageBodyChangesForTool, type AcpmuxSendCallPart } from "./acpmuxSends";
import { agentMessage, type AgentMessage } from "./agentMessages";
import { dispatchCall, type DispatchCall } from "./dispatchCalls";
import { whoElseCall, type WhoElseCall } from "./whoElseCalls";
import { isCmuxExec } from "./cmuxExec";
import { mcpCall, mcpDescription, mcpIsObservational, mcpKey } from "./mcpCalls";
import { subsessionCall, type SubsessionCall } from "./subsessionCalls";
import { forumCall, type ForumCall } from "./forumCalls";
import { forumShellCallShown } from "./forumShellCalls";
import type { ForumCardLook } from "./ForumCallCard";
import { experimentArm } from "../../../experiments/experiment";
import { forumCallLook, type ForumCallLook } from "./forumCall.experiment";
import { agentCall, type AgentCall } from "./agentCalls";
import { isThought, mergeThoughts } from "./thoughts";
import { finishedBackgroundPhrase, isFoldedRun } from "./toolRunSummary";
import { commandGroupSaid } from "./commandActions";
import { readPath } from "./readPath";

/// The kinds of call that group with their neighbors.
export type ToolGroupKind = "commands" | "reads" | "edits" | "searches";

export type ToolGroup =
  /// Its calls, with any thought that came between two of them in its place (`groupCalls` lists
  /// only the calls).
  | { type: "group"; kind: ToolGroupKind; items: AcpmuxActivity[] }
  | { type: "message"; item: AcpmuxActivity; message: AgentMessage }
  /// A first-class dispatch/steer/report operation, kept visible beside folded tool work.
  | { type: "dispatch"; item: AcpmuxActivity; call: DispatchCall }
  /// "Who else is working on these files" (whoElseCalls.ts): its answer as one card, whether the
  /// agent asked through the acpmux MCP tool or `acpmux who-else --json` in a shell.
  | { type: "whoElse"; item: AcpmuxActivity; call: WhoElseCall }
  /// A message a shell `acpmux send` (acpmuxSends.ts) or the acpmux MCP send's batch, file or tag
  /// shape (acpmuxMcpSends.ts) sent: the sent-message row (SentMessageLine.tsx). A call that sent
  /// several (a batch) is one entry per message, all with the same `item`.
  | { type: "send"; item: AcpmuxActivity; send: AcpmuxSendCallPart }
  /// Two or more sent messages in a row (`SentEntry`: a shell or MCP `acpmux send`, a message card, a
  /// sub-session's `send_message`), from one call (a shell loop of sends) or adjacent calls: one
  /// closed line, "Sent 8 messages", that opens to each message's row (SentMessageLine.tsx
  /// `SentMessageGroup`; Leo, 2026-11-04: "why arent these collapsed/collapsible"). `items` are the
  /// calls, each once; `entries` every message, in order.
  | { type: "sendGroup"; items: AcpmuxActivity[]; entries: SentEntry[] }
  /// A sub-session started, sent a message or waited on (subsessionCalls.ts), each its own card.
  | { type: "subsession"; item: AcpmuxActivity; call: SubsessionCall }
  /// Adjacent start_session calls become one disclosure row with one expandable child per session.
  | {
      type: "subsessionGroup";
      items: AcpmuxActivity[];
      calls: Extract<SubsessionCall, { tool: "start" }>[];
    }
  /// A cmux-forum post, reply or search (forumCalls.ts): the thread or the hits as one card. An
  /// `agent-forum` shell call (forumShellCalls.ts) is one too in the `forum-call-card` experiment's
  /// `look`; off, the default, it stays a shell row.
  | { type: "forum"; item: AcpmuxActivity; call: ForumCall; look?: ForumCardLook }
  /// A Claude Task or Agent call no subagent record claimed (agentCalls.ts): its subagent's card.
  | { type: "agentCall"; item: AcpmuxActivity; call: AgentCall }
  /// Consecutive calls to one MCP server's tool (mcpCalls.ts), one or more.
  | { type: "mcp"; items: AcpmuxActivity[] }
  | { type: "item"; item: AcpmuxActivity };

type Tool = NonNullable<AcpmuxActivity["tool"]>;

/// One message to another agent, as its own entry: what a `sendGroup` gathers.
export type SentEntry =
  | Extract<ToolGroup, { type: "send" }>
  | Extract<ToolGroup, { type: "message" }>
  | { type: "subsession"; item: AcpmuxActivity; call: Extract<SubsessionCall, { tool: "send" }> };

export const isSentEntry = (group: ToolGroup): group is SentEntry =>
  group.type === "send" || group.type === "message" || (group.type === "subsession" && group.call.tool === "send");

/// The group a call joins, or nil for a call drawn on its own. Only calls with a command line
/// are commands; an MCP call can also say "execute". An edit still waiting for its permission
/// ("pending") is drawn as the call, not as "Edited" (cx-p5fgx).
export function toolGroupKind(tool: Tool): ToolGroupKind | undefined {
  // By what the call did, whichever harness named it (toolNames.ts): a Claude Code Grep searches.
  switch (toolKind(tool)) {
    case "execute":
      // A finished shell read of one file is a read (readPath.ts), as every harness's read is.
      if (!tool.command) return undefined;
      return !isRunning(tool) && tool.background?.state !== "running" && readPath(tool) ? "reads" : "commands";
    case "read":
      return "reads";
    case "edit":
    case "delete":
    case "move":
    case "fileChange":
      return tool.status === "pending" ? undefined : "edits";
    case "search":
      return "searches";
    default:
      return undefined;
  }
}

/// Consecutive calls of one kind form a group; a call of another kind ends it. A thought between
/// two commands, reads or searches stays inside their group, in its place, so thinking between
/// calls never splits one run of reads into many small groups (Leo 2026-10-21: "it can consolidate
/// a ton of these tool calls"). The thoughts that lead into a run of commands, reads or searches
/// open its group, as Claude Code desktop draws a run's thinking first inside it; they keep their
/// own rows when the run stays one call. A thought before any other entry ends the group. Commands, reads
/// and searches group from two calls; an edit with a diff groups alone, so it still reads "Edited
/// App.tsx +12 -3". Calls to one MCP tool group from one call, so even a lone one reads as what it
/// did. A lone call of any other kind keeps its own row and title. Consecutive thoughts are one
/// thought (thoughts.ts `mergeThoughts`).
/// `forumLook` is the `forum-call-card` arm (forumCall.experiment.ts): off, the default, keeps an
/// `agent-forum` shell call a shell row. ToolRows passes the arm it follows live, so a Settings switch
/// regroups at once.
type MessageFileState = {
  files: Map<string, string>;
  endedAt: Map<string, number | undefined>;
  mutationEndedAt: number;
  mutationUnsettled: boolean;
};

function noteMutation(state: MessageFileState, tool: Tool, endedAt: number | undefined): void {
  const ended = tool.background
    ? tool.background.state === "completed" || tool.background.state === "failed" || tool.background.state === "stopped"
    : tool.status === "completed" || tool.status === "failed";
  if (
    !ended ||
    endedAt === undefined ||
    !Number.isFinite(endedAt) ||
    (tool.startedAt !== undefined && (!Number.isFinite(tool.startedAt) || tool.startedAt > endedAt))
  )
    state.mutationUnsettled = true;
  else state.mutationEndedAt = Math.max(state.mutationEndedAt, endedAt);
}

function isOrderedWriter(state: MessageFileState, tool: Tool, endedAt: number | undefined): boolean {
  return (
    !state.mutationUnsettled &&
    tool.startedAt !== undefined &&
    Number.isFinite(tool.startedAt) &&
    tool.startedAt >= state.mutationEndedAt &&
    endedAt !== undefined &&
    tool.startedAt <= endedAt
  );
}

function trackMessageFiles(
  state: MessageFileState,
  tool: Tool | undefined,
  mcpChecked: boolean,
  named: ReturnType<typeof mcpCall>,
): void {
  if (!tool) return;
  // A parsed MCP action must itself be observational: a generic ACP read/search/fetch kind
  // cannot make write_file or read_and_write safe. Explicit mutation kinds still invalidate.
  // Observational status or missing timestamps cannot replace a producer or block a later one.
  const parsedMcp = !tool.command && (mcpChecked ? named : mcpCall(tool));
  const observationalKind = tool.kind === "read" || tool.kind === "search" || tool.kind === "fetch";
  const observational = parsedMcp
    ? mcpIsObservational(parsedMcp) && (!tool.kind || observationalKind)
    : observationalKind;
  if (!tool.command && !tool.diffs?.length && !tool.background && observational) return;
  const endedAt = tool.background ? tool.background.endedAt : tool.endedAt;
  // A file tool (Claude Code's Write) that wrote a whole message file: a later
  // `acpmux send ... < path` renders its words (Leo 2026-10-26: "Either show it direct
  // without or you just render it").
  const written = writtenFile(tool);
  if (written && endedAt !== undefined && Number.isFinite(endedAt)) {
    const ordered = isOrderedWriter(state, tool, endedAt);
    noteMutation(state, tool, endedAt);
    state.files.clear();
    state.endedAt.clear();
    if (ordered) {
      state.files.set(written.path, written.text);
      state.endedAt.set(written.path, endedAt);
    }
    return;
  }
  // A failed or still-running writer did not produce a durable body. Clear the bounded
  // producer set so a later send cannot display stale content from an earlier call.
  if (
    !tool.command ||
    tool.status !== "completed" ||
    (tool.exitCode !== undefined && tool.exitCode !== 0) ||
    (tool.background && tool.background.state !== "completed")
  ) {
    noteMutation(state, tool, endedAt);
    state.files.clear();
    state.endedAt.clear();
    return;
  }
  // A background call's foreground row can finish before the actual shell. Use the
  // background completion timestamp for provenance; without it, ordering against a later
  // send is unknown and the body must remain unresolved.
  if (endedAt === undefined || !Number.isFinite(endedAt)) {
    noteMutation(state, tool, endedAt);
    state.files.clear();
    state.endedAt.clear();
    return;
  }
  const changes = recordedMessageBodyChangesForTool(tool);
  const ordered = isOrderedWriter(state, tool, endedAt);
  if (changes.length) noteMutation(state, tool, endedAt);
  for (let i = 0; i < changes.length; i += 1) {
    const change = changes[i]!;
    if ("reset" in change) {
      state.files.clear();
      state.endedAt.clear();
      continue;
    }
    if (change.text === undefined) {
      state.files.delete(change.path);
      state.endedAt.delete(change.path);
    } else {
      // A newly accepted producer supersedes every previous path spelling. We cannot resolve
      // aliases without filesystem access, so clear all candidates before recording it.
      state.files.clear();
      state.endedAt.clear();
      if (!ordered) continue;
      state.files.set(change.path, change.text);
      state.endedAt.set(change.path, endedAt);
      while (state.files.size > 64) state.files.delete(state.files.keys().next().value!);
    }
  }
}

type KeptToolGroups = {
  forumLook: ForumCallLook;
  length: number;
  items: readonly AcpmuxActivity[];
  tools: readonly (Tool | undefined)[];
  texts: readonly string[];
  statuses: readonly (string | undefined)[];
  outputs: readonly (string | undefined)[];
  commands: readonly (string | undefined)[];
  inputs: readonly (string | undefined)[];
  titles: readonly (string | undefined)[];
  exitCodes: readonly (number | undefined)[];
  groups: ToolGroup[];
};
const toolGroupsCache = new WeakMap<readonly AcpmuxActivity[], KeptToolGroups>();

function sameToolGroupInputs(
  items: readonly AcpmuxActivity[],
  forumLook: ForumCallLook,
  kept: KeptToolGroups,
): boolean {
  if (kept.forumLook !== forumLook || kept.length !== items.length) return false;
  for (let i = 0; i < items.length; i += 1) {
    const item = items[i]!;
    if (item !== kept.items[i] || item.text !== kept.texts[i]) return false;
    const tool = item.tool;
    if (tool !== kept.tools[i]) return false;
    if (
      tool !== undefined &&
      (tool.status !== kept.statuses[i] ||
        tool.output !== kept.outputs[i] ||
        tool.command !== kept.commands[i] ||
        tool.inputSummary !== kept.inputs[i] ||
        tool.title !== kept.titles[i] ||
        tool.exitCode !== kept.exitCodes[i])
    ) {
      return false;
    }
  }
  return true;
}

export function toolGroups(
  items: readonly AcpmuxActivity[],
  forumLook: ForumCallLook = experimentArm(forumCallLook),
): ToolGroup[] {
  const kept = toolGroupsCache.get(items);
  if (kept && sameToolGroupInputs(items, forumLook, kept)) return kept.groups;
  const result = computeToolGroups(items, forumLook);
  const n = items.length;
  const snapItems: AcpmuxActivity[] = [];
  const snapTools: (Tool | undefined)[] = [];
  const snapTexts: string[] = [];
  const snapStatuses: (string | undefined)[] = [];
  const snapOutputs: (string | undefined)[] = [];
  const snapCommands: (string | undefined)[] = [];
  const snapInputs: (string | undefined)[] = [];
  const snapTitles: (string | undefined)[] = [];
  const snapExitCodes: (number | undefined)[] = [];
  for (let i = 0; i < n; i += 1) {
    const item = items[i]!;
    const tool = item.tool;
    snapItems.push(item);
    snapTools.push(tool);
    snapTexts.push(item.text);
    snapStatuses.push(tool?.status);
    snapOutputs.push(tool?.output);
    snapCommands.push(tool?.command);
    snapInputs.push(tool?.inputSummary);
    snapTitles.push(tool?.title);
    snapExitCodes.push(tool?.exitCode);
  }
  toolGroupsCache.set(items, {
    forumLook,
    length: n,
    items: snapItems,
    tools: snapTools,
    texts: snapTexts,
    statuses: snapStatuses,
    outputs: snapOutputs,
    commands: snapCommands,
    inputs: snapInputs,
    titles: snapTitles,
    exitCodes: snapExitCodes,
    groups: result,
  });
  return result;
}

function computeToolGroups(items: readonly AcpmuxActivity[], forumLook: ForumCallLook): ToolGroup[] {
  const groups: ToolGroup[] = [];
  // One turn's bounded, transcript-recorded message files. A later Bash `acpmux send - <file>`
  // may use a body written by an earlier Bash call; no host filesystem read is allowed here.
  const fileState: MessageFileState = {
    files: new Map<string, string>(),
    endedAt: new Map<string, number | undefined>(),
    mutationEndedAt: -Infinity,
    mutationUnsettled: false,
  };
  const messageFiles = fileState.files;
  const messageFileEndedAt = fileState.endedAt;
  let run: { kind: ToolGroupKind; items: AcpmuxActivity[]; lead: number } | undefined;
  let mcp: { key: string; items: AcpmuxActivity[] } | undefined;
  let subsessionGroup:
    | {
        items: AcpmuxActivity[];
        calls: Extract<SubsessionCall, { tool: "start" }>[];
      }
    | undefined;
  // Thoughts after the open run's latest call: they join it if a call of its kind comes next.
  let held: AcpmuxActivity[] = [];
  // Thoughts no run holds yet: they lead the next run of commands, reads or searches, or draw on
  // their own before whatever else comes.
  let lead: AcpmuxActivity[] = [];
  const flushLead = () => {
    for (const thought of lead) groups.push({ type: "item", item: thought });
    lead = [];
  };
  /// `keep`: the open run's trailing thoughts wait to lead whatever comes next.
  const close = (keep = false) => {
    if (subsessionGroup) {
      if (subsessionGroup.calls.length === 1)
        groups.push({ type: "subsession", item: subsessionGroup.items[0]!, call: subsessionGroup.calls[0]! });
      else groups.push({ type: "subsessionGroup", ...subsessionGroup });
      subsessionGroup = undefined;
    }
    if (mcp) groups.push({ type: "mcp", items: mcp.items });
    mcp = undefined;
    if (run) {
      const lone = run.items[run.lead]!.tool!;
      // Reads never gather under a "Read N files" line: each stays its own row, as the Codex app
      // lists them (Lucas, 2026-11-14: "we shouldn't nest reading files").
      if (run.kind === "reads") for (const item of run.items) groups.push({ type: "item", item });
      else if (run.items.length - run.lead >= 2 || (run.kind === "edits" && lone.diffs?.length))
        groups.push({ type: "group", kind: run.kind, items: run.items });
      else for (const item of run.items) groups.push({ type: "item", item });
      run = undefined;
    }
    if (keep) lead.push(...held);
    else for (const thought of held) groups.push({ type: "item", item: thought });
    held = [];
  };
  for (const item of mergeThoughts(items)) {
    // A thought inside an open run of commands, reads or searches waits in `held` for the run's
    // next call; any other thought (none open, or an edits run) closes what is open and waits in
    // `lead` to open the next run.
    if (isThought(item)) {
      if (run && run.kind !== "edits") held.push(item);
      else {
        close(true);
        lead.push(item);
      }
      continue;
    }
    const tool = item.tool;
    const whoElse = tool ? whoElseCall(item) : undefined;
    const dispatch = tool && !whoElse ? dispatchCall(item) : undefined;
    let send = tool && !dispatch ? acpmuxSendCalls(tool, messageFiles) : undefined;
    if (send && messageFiles.size) {
      const startsAt = tool?.startedAt;
      let ordered = startsAt !== undefined;
      if (ordered) {
        for (const end of messageFileEndedAt.values()) {
          if (end === undefined || end > startsAt!) {
            ordered = false;
            break;
          }
        }
      }
      if (!ordered) {
        messageFiles.clear();
        messageFileEndedAt.clear();
        send = tool && !dispatch ? acpmuxSendCalls(tool) : undefined;
      }
    }
    if (!send && tool && !dispatch && !whoElse) send = acpmuxMcpSends(tool);
    const message = tool && !dispatch && !whoElse && !send ? agentMessage(tool) : undefined;
    const mcpChecked = Boolean(tool && !dispatch && !whoElse && !send && !message);
    const named = mcpChecked ? mcpCall(tool!) : undefined;
    const subsession = named && subsessionCall(tool!, named);
    // A forum post, reply or search draws as its card; the server's other tools keep their rows. An
    // `agent-forum` shell command does too, in the experiment's look.
    const forumMcp =
      tool && !dispatch && !whoElse && !send && !message && !subsession ? forumCall(tool, named) : undefined;
    const forumShell =
      tool && !forumMcp && !dispatch && !whoElse && !send && !message && !named
        ? forumShellCallShown(item, forumLook)
        : undefined;
    const forum = forumMcp ?? forumShell;
    const call = subsession || forum ? undefined : named;
    const agent = tool && !dispatch && !whoElse && !send && !message && !named && !forum ? agentCall(tool) : undefined;
    // A cmux script is its own row even beside another: each says what it did (cmuxExec.ts).
    // So is a described call, as Claude Code desktop draws each with its own words (mcpDescription).
    const key = call && (isCmuxExec(call) || mcpDescription(call) ? `${mcpKey(call)}\u0000${tool!.id}` : mcpKey(call));
    if (subsession?.tool === "start") {
      if (subsessionGroup) {
        subsessionGroup.items.push(item);
        subsessionGroup.calls.push(subsession);
      } else {
        close();
        flushLead();
        subsessionGroup = { items: [item], calls: [subsession] };
      }
      trackMessageFiles(fileState, tool, mcpChecked, named);
      continue;
    }
    if (key && mcp?.key === key) {
      mcp.items.push(item);
      trackMessageFiles(fileState, tool, mcpChecked, named);
      continue;
    }
    // A dispatch keeps its own card even when it ran as a shell (`acpmux dispatch` in a Shell call).
    const kind =
      tool && !whoElse && !dispatch && !send && !message && !subsession && !forum && !call && !agent
        ? toolGroupKind(tool)
        : undefined;
    if (kind && run?.kind === kind) {
      run.items.push(...held, item);
      held = [];
      trackMessageFiles(fileState, tool, mcpChecked, named);
      continue;
    }
    close(true);
    if (kind && kind !== "edits") {
      run = { kind, items: [...lead, item], lead: lead.length };
      lead = [];
      trackMessageFiles(fileState, tool, mcpChecked, named);
      continue;
    }
    flushLead();
    if (whoElse) groups.push({ type: "whoElse", item, call: whoElse });
    else if (dispatch) groups.push({ type: "dispatch", item, call: dispatch });
    else if (send) for (const part of send) groups.push({ type: "send", item, send: part });
    else if (message) groups.push({ type: "message", item, message });
    else if (subsession) groups.push({ type: "subsession", item, call: subsession });
    else if (forumShell) groups.push({ type: "forum", item, call: forumShell, look: forumLook as ForumCardLook });
    else if (forum) groups.push({ type: "forum", item, call: forum });
    else if (agent) groups.push({ type: "agentCall", item, call: agent });
    else if (key) mcp = { key, items: [item] };
    else if (kind) run = { kind, items: [item], lead: 0 };
    else groups.push({ type: "item", item });
    trackMessageFiles(fileState, tool, mcpChecked, named);
  }
  close();
  flushLead();
  return withSendGroups(groups);
}

/// Every shell or MCP `acpmux send` message among `groups`, a group's each as its own entry, in order.
export function sendEntries(groups: readonly ToolGroup[]): Extract<ToolGroup, { type: "send" }>[] {
  const out: Extract<ToolGroup, { type: "send" }>[] = [];
  for (let i = 0; i < groups.length; i += 1) {
    const group = groups[i]!;
    if (group.type === "send") {
      out.push(group);
    } else if (group.type === "sendGroup") {
      const entries = group.entries;
      for (let j = 0; j < entries.length; j += 1) {
        const entry = entries[j]!;
        if (entry.type === "send") out.push(entry);
      }
    }
  }
  return out;
}

/// `groups` with each run of two or more consecutive sent messages as one `sendGroup`. A lone send
/// keeps its own row.
function withSendGroups(groups: ToolGroup[]): ToolGroup[] {
  let run = 0;
  for (let at = 0; at < groups.length && run < 2; at += 1) run = isSentEntry(groups[at]!) ? run + 1 : 0;
  if (run < 2) return groups;
  const out: ToolGroup[] = [];
  for (let at = 0; at < groups.length;) {
    let end = at;
    while (end < groups.length && isSentEntry(groups[end]!)) end += 1;
    if (end - at < 2) {
      out.push(groups[at]!);
      at += 1;
      continue;
    }
    const entries = groups.slice(at, end) as SentEntry[];
    const items: AcpmuxActivity[] = [];
    for (const entry of entries) if (items.at(-1) !== entry.item) items.push(entry.item);
    out.push({ type: "sendGroup", items, entries });
    at = end;
  }
  return out;
}

/// The one whole file a completed file tool wrote, by its absolute path: a single diff with no old
/// text (Claude Code's Write, a new file) whose new text is the file, not a hunk of it (an input
/// diff is marked a fragment only because the page never saw the file around it). Nil for edits,
/// several files, MCP tools (their names, not their kinds, say what they do) and paths whose
/// spelling depends on the cwd.
export function writtenFile(tool: Tool): { path: string; text: string } | undefined {
  if (tool.kind !== "edit" || tool.command || mcpCall(tool) || tool.status !== "completed" || tool.background)
    return undefined;
  if (tool.diffs?.length !== 1) return undefined;
  const diff = tool.diffs[0]!;
  if (diff.oldText !== undefined || (diff.fragment && !diff.fromInput)) return undefined;
  const path = diff.path;
  if (!path.startsWith("/") || path.includes("//") || path.includes("/./") || path.includes("/../")) return undefined;
  return { path, text: diff.newText };
}

/// The id a group is known by: its first call's, since thoughts that led into the run may come
/// before it (the same id the group had before a thought joined it).
export function groupId(items: readonly AcpmuxActivity[]): string | undefined {
  return items.find((item) => item.tool)?.tool?.id;
}

/// A group's calls, without the thoughts between them.
export function groupCalls(items: readonly AcpmuxActivity[]): AcpmuxActivity[] {
  return items.filter((item) => item.tool);
}

/// A file change (an edit, a delete, a move) still waiting for its permission: its row stays in
/// sight, never folded under a run's summary line, so the change it asks about can be seen. One
/// with nothing to ask about yet is not waiting on anyone: Claude Code names a Write or an Edit as
/// its block starts, pending with no input (acpmux claude_stdio/early_calls.rs), while the model
/// still writes it. That call is in flight, on the live line like any other, never a row of its own
/// as well (Leo, 2026-11-07, on "Writing a file" over "Write 12s": "sometimes you can just combine
/// the, like, whatever command or action you're doing sooner than you do").
export function awaitsPermission(tool: Tool | undefined): boolean {
  return tool?.status === "pending" && isFileChange(tool) && namesChange(tool);
}

const isFileChange = (tool: Tool) =>
  tool.kind === "edit" || tool.kind === "delete" || tool.kind === "move" || tool.kind === "fileChange";

/// Whether a file call says what it changes yet: a file, a diff, or any input.
function namesChange(tool: Tool): boolean {
  return Boolean(
    tool.diffs?.length ||
    tool.locations?.length ||
    editedPaths(tool).length ||
    /[^\s{}[\]]/.test(tool.inputSummary ?? ""),
  );
}

export function isRunning(tool: Tool): boolean {
  return tool.status === "pending" || tool.status === "in_progress";
}

/// Whether a call's output shapes a row of its own that the loop in `toolGroups` makes from it, not
/// a command row: a who-else answer, a dispatch card, or a sent-message row per recipient (a single
/// `acpmux send`, a batch, the acpmux MCP send), each reading its state or answer out of the call's
/// output. The same readers in the same order as `toolGroups`; liveToolOutput.ts keeps such a
/// call's output updates on the pane, so those rows take each one.
export function outputShapesRows(item: AcpmuxActivity): boolean {
  const tool = item.tool;
  if (!tool) return false;
  return Boolean(
    whoElseCall(item) ||
    dispatchCall(item) ||
    forumShellCallShown(item) ||
    acpmuxSendCalls(tool) ||
    acpmuxMcpSends(tool),
  );
}

/// A shell call in flight with nothing to show yet: Claude sends a call before its input, which
/// the model is still writing (a Bash with no command for up to 20s), and one a turn left that way
/// never gets any. Its row would only say "Running a command", so the transcript draws none
/// (conversation/turns.ts `withoutDrafts`): the live line names it ("Writing a command"), and its
/// row comes with its input. A file change named before its input is one too ("Writing a file"):
/// it changes nothing until its file comes, so a turn stopped before then draws no row and no
/// edited-files card for it. Only those: another tool may take no input at all (`{}`), and its row
/// is the only record that it ran.
export function isDraftCall(tool: Tool): boolean {
  if (isRunning(tool) && isFileChange(tool) && !namesChange(tool)) return true;
  return (
    isRunning(tool) &&
    tool.kind === "execute" &&
    isBareShellName(tool, tool.title) &&
    // A description alone is still nothing to show: a running row reads as its command, never as
    // Bash's description (commandActions.ts commandSaid).
    !tool.output &&
    !tool.background &&
    !tool.diffs?.length &&
    !tool.locations?.length &&
    !tool.images?.length &&
    !/[^\s{}[\]]/.test(tool.inputSummary ?? "")
  );
}

/// A call that failed: its status says so or its command exited nonzero.
export function isFailed(tool: Tool): boolean {
  return tool.status === "failed" || (tool.exitCode !== undefined && tool.exitCode !== 0);
}

/// Whether a call counts as failed on a run's header ("(2 failed)"): it failed, or the shell it
/// left in the background failed there (direct.ts `markBackgroundCall` keeps the launch's
/// "completed" status and sets `background.state`).
export const countsFailed = (tool: Tool): boolean => isFailed(tool) || tool.background?.state === "failed";

/// The distinct files a run of reads opened, by their locations (model.ts `pathKey`), or one per
/// call without any.
function readCount(items: readonly AcpmuxActivity[]): number {
  const paths = new Set<string>();
  let unnamed = 0;
  for (const item of items) {
    const locations = item.tool?.locations ?? [];
    if (!locations.length) unnamed++;
    for (const location of locations) paths.add(pathKey(location));
  }
  return paths.size + unnamed;
}

/// The group's line, without the edit counts its row draws in the diff colors. `files` are the
/// paths an edit group changed: one names its file, more count them.
export function toolGroupLabel(
  t: Translate,
  kind: ToolGroupKind,
  items: readonly AcpmuxActivity[],
  files: readonly string[] = [],
): string {
  const calls = groupCalls(items);
  const running = calls.some((item) => isRunning(item.tool!));
  switch (kind) {
    case "commands": {
      // A finished run whose background tasks ended leads with them, as Claude Code desktop's
      // header does, joined as the run's sentence: "Finished 2 background tasks and ran 3 commands"
      // (toolRunSummary.ts).
      const finished = running ? undefined : finishedBackgroundPhrase(t, calls);
      // Commands that all did one thing say it, "Searched memory twice" (commandActions.ts).
      if (!finished) {
        const tools: Tool[] = [];
        for (let i = 0; i < calls.length; i += 1) tools.push(calls[i]!.tool!);
        return commandGroupSaid(t, tools) ?? t(running ? "tools.running" : "tools.ran", { n: calls.length });
      }
      const ran = calls.length === 1 ? t("toolRun.ran.one") : t("toolRun.ran.other", { n: calls.length });
      const text = `${finished}${t("toolRun.and")}${ran}`;
      return text.charAt(0).toUpperCase() + text.slice(1);
    }
    case "reads": {
      const n = readCount(calls);
      return t(n === 1 ? "tools.read.one" : "tools.read.other", { n });
    }
    case "searches":
      return t("tools.searched", { n: calls.length });
    case "edits": {
      // Calls without a diff (a delete or move the agent did not diff) count as a file each.
      let undiffed = 0;
      for (let i = 0; i < calls.length; i += 1) {
        if (!calls[i]!.tool?.diffs?.length) undiffed += 1;
      }
      const n = files.length + undiffed;
      return n === 1 && files.length === 1
        ? t("tools.edited.file", { file: fileName(files[0]!) })
        : t("tools.edited.files", { n });
    }
  }
}

/// A finished call's run time, from its first event to the one that ended it: "840ms", "4.2s", "2m 5s",
/// "1h 4m 3s" (as a running call's time reads, RunningTime.tsx). A shell that went on in the background
/// ran until it ended there, and has no time while it runs.
export function toolDuration(t: Translate, tool: Tool): string | undefined {
  const end = tool.background ? tool.background.endedAt : tool.endedAt;
  if (tool.startedAt === undefined || end === undefined) return undefined;
  const ms = end - tool.startedAt;
  // Stamped at one moment, it measured nothing: no "0ms" (spanDuration in turns.ts).
  if (!(ms > 0)) return undefined;
  if (ms < 1000) return t("duration.ms", { n: ms });
  if (ms < 60_000) return t("duration.s", { n: (ms / 1000).toFixed(1) });
  const seconds = Math.round(ms / 1000);
  if (seconds < 3600) return t("duration.m", { m: Math.floor(seconds / 60), s: seconds % 60 });
  const h = Math.floor(seconds / 3600);
  const m = Math.floor((seconds % 3600) / 60);
  const s = seconds % 60;
  let formatted = `${h}h`;
  if (m) formatted += ` ${m}m`;
  if (s) formatted += ` ${s}s`;
  return formatted;
}

/// The last path component, for "Edited App.tsx".
export function fileName(path: string): string {
  let end = path.length;
  while (end > 0 && path.charCodeAt(end - 1) === 47) end -= 1;
  if (end === 0) return path;
  const slash = path.lastIndexOf("/", end - 1);
  return slash < 0 && end === path.length ? path : path.slice(slash + 1, end);
}

/// A folded run's entries in stretches: a coordination card (a message, a sub-session started,
/// messaged or waited on) stays in sight, its own stretch, and the work between cards folds under
/// its own summary line ("Edited a file, read 6 files, ran 4 commands") once it holds two calls in
/// more than one entry, so one card never leaves the whole run spread out as a list
/// (Leo 2026-10-21: "it can consolidate a ton of these tool calls"). A run that is not folded
/// (`foldRun`, the Codex-style runs) is one stretch that folds nothing.
/// An aside between runs (`isAside`) splits them the same way a card does.
export type RunStretch = { from: number; groups: ToolGroup[]; items: AcpmuxActivity[]; fold: boolean };

export function runStretches(row: Pick<AcpmuxRow, "foldRun">, groups: readonly ToolGroup[]): RunStretch[] {
  const stretches: RunStretch[] = [];
  let current: RunStretch | undefined;
  const close = () => {
    if (current) current.fold = current.groups.length > 1 && isFoldedRun(current.items);
    current = undefined;
  };
  groups.forEach((group, at) => {
    const items = "items" in group ? group.items : [group.item];
    if (row.foldRun === true && (staysInSight(group) || isAside(group))) {
      close();
      stretches.push({ from: at, groups: [group], items, fold: false });
      return;
    }
    if (!current) stretches.push((current = { from: at, groups: [], items: [], fold: false }));
    current.groups.push(group);
    current.items.push(...items);
  });
  close();
  if (row.foldRun !== true) for (const stretch of stretches) stretch.fold = false;
  return stretches;
}

/// The agent's short aside between two runs of calls (turns.ts mergeShortNotes): it ends the
/// stretch before it and starts another, so each run of calls between asides folds under its own
/// line and counts only its own calls, and a later run never joins an earlier one's line across the
/// aside (Leo, 2026-11-07: "this is counting the total amount of tool calls across both these things,
/// and, like, including your little chatter in between"). The whole turn's count is the "Worked for"
/// line's (turns.ts `workedCalls`).
export function isAside(group: ToolGroup): boolean {
  return group.type === "item" && group.item.kind === "note" && !group.item.tool;
}

/// How a run's stretch starts, one answer for ToolRows (TurnRows.tsx) to draw and for model.ts to
/// estimate, so the two never drift apart. `lineOpen`: a folding stretch's summary line starts open
/// (`runOpen`, a steered turn's opened Worked for). `groupsClosed`: the groups of a stretch a folded
/// run keeps on their own lines start closed (ToolGroupRow `folded`), unless `runOpen` opens them too.
export function stretchStart(row: AcpmuxRow, stretch: RunStretch): { lineOpen: boolean; groupsClosed: boolean } {
  return {
    lineOpen: stretch.fold && row.runOpen === true,
    groupsClosed: row.foldRun === true && !stretch.fold && row.runOpen !== true,
  };
}

/// An entry a folded run keeps in sight beside its summary lines: a coordination card (who else
/// works on these files among them), or a file
/// change still waiting for its permission (toolGroups.ts `awaitsPermission`). Other edits fold with
/// the rest of the work and the line names them (Leo 2026-10-22: "this is pretty good ui: … the
/// collapsing i mean"); the turn's edited-files card lists them once it ends.
export function staysInSight(group: ToolGroup): boolean {
  if (
    group.type === "message" ||
    group.type === "send" ||
    group.type === "sendGroup" ||
    group.type === "subsession" ||
    group.type === "subsessionGroup" ||
    group.type === "agentCall" ||
    group.type === "dispatch" ||
    group.type === "whoElse" ||
    group.type === "forum"
  )
    return true;
  // A pending change draws as its own item (toolGroups.ts `toolGroupKind`); any entry holding one
  // stays in sight all the same.
  return ("items" in group ? group.items : [group.item]).some((item) => awaitsPermission(item.tool));
}
