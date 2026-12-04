// The Mac chat's display plan: what the pane draws for a settled chat, in a form another renderer
// can be held to (the iPhone chat, cmux-tui/crates/cmux-chat-plan). Aziz, 2026-12-03: "the decision
// of whether something is shown in the agent GUI chat on iOS must be in full parity with Mac".
//
// It runs the pane's own code, nothing of its own: the records fold through the real reducer
// (`AcpmuxDirectClient.replay`, as the chat simulator does), then through the chain the pane draws a
// shown chat with (App.tsx `allSourceRows` and `silentSplit`, pane/useTurnActions.ts
// `turnRowsShownFrom`), and each drawn row is read with the functions its component draws it with
// (TurnRows.tsx `ToolRows`: `visibleToolItems`, `toolGroups`, `runStretches`, `stretchStart`;
// `toolGroupLabel`, `toolRunSummary`; ToolRow.tsx `toolLabel`; turns.ts `workedLabel`, `footerLabel`).
//
// Two states: `closed`, the chat as it opens (no fold the reader opened), and `open`, every "Worked
// for" opened, as a tap on each line opens it (viewFolds.ts opens the same set for Thinking).
import { AcpmuxDirectClient, type EventRecord } from "../direct";
import type { AcpmuxActivity, AcpmuxRow, AcpmuxSnapshot } from "../model";
import { detailParts, showsHooks, showsThoughts, type ChatDetail } from "../chatDetail";
import { withHookRuns } from "../conversation/hookRun";
import { oneRecap } from "../conversation/oneRecap";
import { shapeThoughts } from "../conversation/thoughts";
import { splitSilentTurns } from "../conversation/silentTurns";
import { withStartedSessions } from "../started/startedSessions";
import { withSubagentLines } from "../subagents/runningTray";
import { subagentRowsFrom } from "../subagents/subagentRows";
import { projectInboxRows } from "../conversation/laneNoticeBatches";
import { withShellRows } from "../shell/shellRuns";
import { groupAskedCalls, withoutAskedCalls } from "../permissions/askRows";
import { footerLabel, isEmptyFooter, trayWaitAgents, turnViewFrom, WORKED, workedLabel } from "../conversation/turns";
import { isWorkedFold, type Folds } from "../conversation/viewFolds";
import { visibleToolItems } from "../conversation/mcpPresentation";
import { runStretches, stretchStart, toolGroupLabel, toolGroups, type ToolGroup } from "../conversation/toolGroups";
import { toolRunSummary } from "../conversation/toolRunSummary";
import { editedPaths } from "../toolPaths";
import { toolLabel } from "../toolPaths";
import { currentTranslator } from "../i18n";

export const PLAN_SCHEMA = "cmux.chat.display-plan/1";

export type PlanItem = { id: string; label: string; tool?: string; status?: string };
export type PlanGroup = {
  type: ToolGroup["type"];
  kind?: string;
  label: string;
  /// Drawn open as the chat opens (a group's own disclosure).
  open: boolean;
  items: PlanItem[];
};
export type PlanStretch = {
  /// The stretch folds under one summary line ("Edited a file, read 6 files, ran 4 commands"),
  /// which opens straight to its calls (ToolRunSteps.tsx: "never another set of group disclosures").
  fold: boolean;
  label?: string;
  open: boolean;
  /// A stretch that does not fold: its groups, each with its own line.
  groups?: PlanGroup[];
  /// A folded stretch: its calls, as the opened line lists them.
  items?: PlanItem[];
};
export type PlanRow = {
  id: string;
  kind: string;
  text?: string;
  label?: string;
  open?: boolean;
  failed?: boolean;
  /// A footer with nothing at rest (turns.ts `isEmptyFooter`): it takes no line.
  empty?: boolean;
  stretches?: PlanStretch[];
};
export type DisplayPlan = {
  schema: typeof PLAN_SCHEMA;
  detail: ChatDetail;
  family?: string;
  closed: PlanRow[];
  open: PlanRow[];
};

/// The snapshot after every record, as session replay leaves it.
export function replayedSnapshot(records: readonly EventRecord[], sessionId: string): AcpmuxSnapshot | undefined {
  let snapshot: AcpmuxSnapshot | undefined;
  const sorted = [...records].sort((a, b) => a.seq - b.seq);
  const client = AcpmuxDirectClient.replay(sessionId, sorted, (next) => (snapshot = next));
  const last = sorted[sorted.length - 1];
  if (last) client.seekReplay(last.seq);
  return snapshot;
}

/// Every "Worked for" fold open, every other fold as the reader left it (none).
const WORKED_OPEN: Folds = { has: (id) => isWorkedFold(id), size: 1 };
const NONE_OPEN: Folds = new Set<string>();

/// The rows the pane draws for this settled chat (useTurnActions.ts `turnRowsShownFrom`, a chat
/// that is not working, opened fresh: no held rows, folds or calls).
export function drawnRows(snapshot: AcpmuxSnapshot, detail: ChatDetail, folds: Folds, family?: string): AcpmuxRow[] {
  // App.tsx `allSourceRows`: a settled chat has no individual permission ask to pull out.
  const all = shapeThoughts(
    oneRecap(withHookRuns([...snapshot.rows], showsHooks(detail)), () => []),
    false,
    showsThoughts(detail),
  );
  const source = splitSilentTurns(all, false).rows;
  const started = withStartedSessions(source, []);
  const rows = withSubagentLines(started, new Map(), false);
  const turns = turnViewFrom([...rows], folds, {
    working: false,
    clockOffset: snapshot.clockOffsetMs,
    turnStartedAtMs: snapshot.turnStartedAtMs,
    agentFamily: family ?? snapshot.summary?.family,
    waitingSteers: snapshot.waitingSteers,
    trayAgents: trayWaitAgents(started),
  });
  const display = projectInboxRows(turns.rows, undefined, turns.reusedRows);
  const subagents = subagentRowsFrom(display, folds);
  return withoutAskedCalls(withShellRows(subagents.rows, []), groupAskedCalls(snapshot.permissionGroups));
}

const itemsOf = (group: ToolGroup): AcpmuxActivity[] => ("items" in group ? group.items : [group.item]);

function itemOf(item: AcpmuxActivity): PlanItem {
  const t = currentTranslator();
  const tool = item.tool;
  if (!tool) return { id: item.id, label: item.text ?? "", tool: item.kind };
  const running = tool.status === "pending" || tool.status === "in_progress" || tool.background?.state === "running";
  const label = toolLabel(
    tool,
    item.text ?? "",
    (command) => (running ? command : t("tools.ranCommand", { command })),
    undefined,
    running ? undefined : t("tools.ranUnnamed"),
  );
  return { id: item.id, label, tool: tool.kind, status: tool.status };
}

/// ToolGroupRow.tsx: commands, reads and searches open by default, one row per call; edits stay
/// closed (each opens to its whole diff), and so does a group a folded run keeps on its own line.
function groupOf(group: ToolGroup, folded: boolean): PlanGroup {
  const t = currentTranslator();
  const items = itemsOf(group);
  if (group.type === "group") {
    const files = group.kind === "edits" ? items.flatMap((item) => (item.tool ? editedPaths(item.tool) : [])) : [];
    return {
      type: group.type,
      kind: group.kind,
      label: toolGroupLabel(t, group.kind, items, [...new Set(files)]),
      open: group.kind !== "edits" && !folded,
      items: items.map(itemOf),
    };
  }
  const only = items.length === 1 ? itemOf(items[0]!) : undefined;
  return {
    type: group.type,
    label: only?.label ?? toolRunSummary(t, items),
    open: false,
    items: items.map(itemOf),
  };
}

function toolsRow(row: AcpmuxRow): PlanRow {
  const t = currentTranslator();
  const items = visibleToolItems(row.items) ?? [];
  const groups = toolGroups(items);
  const stretches = runStretches(row, groups).map((stretch): PlanStretch => {
    const start = stretchStart(row, stretch);
    if (stretch.fold)
      return {
        fold: true,
        label: toolRunSummary(t, stretch.items),
        open: start.lineOpen,
        items: stretch.items.filter((item) => item.tool).map(itemOf),
      };
    return { fold: false, open: false, groups: stretch.groups.map((group) => groupOf(group, start.groupsClosed)) };
  });
  return { id: row.id, kind: "tools", stretches };
}

/// One drawn row as the plan names it.
export function planRow(row: AcpmuxRow, folds: Folds): PlanRow {
  const t = currentTranslator();
  switch (row.kind) {
    case "user":
      return { id: row.id, kind: "prompt", text: row.text ?? "" };
    case "assistant":
      return { id: row.id, kind: "reply", text: row.text ?? "", failed: row.failed || undefined };
    case WORKED:
      // A stopped turn's fold draws open until the reader closes it (turns.ts `shapeTurn`), so the
      // row says whether it is open, not the reader's folds.
      return { id: row.id, kind: "worked", label: workedLabel(t, row), open: row.foldOpen ?? folds.has(row.id) };
    case "turnSummary":
      return {
        id: row.id,
        kind: "footer",
        label: footerLabel(t, row),
        failed: row.failed || undefined,
        empty: isEmptyFooter(row) || undefined,
      };
    case "activity":
      return toolsRow(row);
    default:
      return { id: row.id, kind: row.kind, text: row.text || undefined };
  }
}

export function macDisplayPlan(
  records: readonly EventRecord[],
  options: { sessionId?: string; family?: string; detail?: ChatDetail } = {},
): DisplayPlan {
  const detail = options.detail ?? "normal";
  const sessionId = options.sessionId ?? records.find((record) => record.sessionId)?.sessionId ?? "sim-session";
  const snapshot = replayedSnapshot(
    records.map((record) => ({ ...record, sessionId })),
    sessionId,
  );
  const plan = (folds: Folds) =>
    snapshot ? drawnRows(snapshot, detail, folds, options.family).map((row) => planRow(row, folds)) : [];
  // Verbose opens every tool group as well (chatDetail.ts `detailParts`); the plan names Normal's.
  void detailParts;
  return {
    schema: PLAN_SCHEMA,
    detail,
    family: options.family,
    closed: plan(NONE_OPEN),
    open: plan(WORKED_OPEN),
  };
}
