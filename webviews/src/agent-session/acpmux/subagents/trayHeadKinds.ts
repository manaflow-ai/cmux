// What the running tray's header counts (SubagentTray.tsx), split by kind (Leo, 2026-11-03: "the top
// should be able to split per background task/scheduled wait/subagent/subsession? ... the top bit aka
// what the collapsed area shows i think can show much more interesting stuf fthan it does now", on a
// header that read only "4 commands 6m 47s" over four commands and a subagent that had finished).
//
// The default arm (trayHeadKinds.experiment.ts `kinds`) reads as Claude desktop's summaries do (#33759,
// "Finished 6 background tasks, ran 5 commands (4 failed)"): what runs, kind by kind (subagents, the
// sessions the agent started, commands, what waits on the person), then what ended in the list, "1
// subagent done", and its failures, "1 failed", which the header draws in the danger colour. A
// session the agent started is a session, not a subagent: it is a chat of its own with its own row in
// the sidebar. A subagent of another model family than the chat's (a Codex subagent under Claude) is
// named by its harness's mark after the counts, as its own line already draws it.
//
// It is computed when the tray's lists change (an event), never per clock tick.
import type { Translate } from "../i18n";
import { subagentStatus } from "../summary/subagentStatusListModel";
import { sessionRetry } from "./retryState";
import { harnessFamily } from "./agentRuns";
import { commandStatus, type TrayItem } from "./runningTray";
import {
  COMMAND_KINDS,
  COMMAND_KIND_COUNT,
  COMMAND_KIND_ICON,
  type CommandKind,
  commandKind,
} from "./trayCommandKinds";

export type TrayHeadKindsArm = "kinds" | "plain" | "sub" | "running";

export type TrayHead = {
  /// The counts, joined with the separator (" · " by default).
  text: string;
  /// What ended failed: drawn after the text in the danger colour ("1 failed"); 0 draws nothing.
  failed: number;
  /// The harnesses of the running subagents and sessions of another model family than the chat's,
  /// each once (at most three), in the order they first show in the list.
  marks: readonly string[];
};

const MAX_MARKS = 3;
const EMPTY_MARKS: readonly string[] = [];
const EMPTY_ITEMS: readonly TrayItem[] = [];

const COMMAND_KIND_INDEX: Record<CommandKind, number> = {
  sends: 0,
  reviews: 1,
  tests: 2,
  builds: 3,
  waits: 4,
  servers: 5,
  commands: 6,
};

export function trayHead(
  t: Translate,
  {
    items,
    finished,
    waiting,
    // Running work is its mark and count now, never "Running in background" (Leo, 2026-11-23).
    working: _working,
    chatHarness,
    arm,
    separator = " · ",
  }: {
    items: readonly TrayItem[];
    finished: readonly TrayItem[];
    waiting: ReadonlySet<string>;
    working: boolean;
    chatHarness: string | undefined;
    arm: TrayHeadKindsArm;
    /// Between the counts (trayKindLine.experiment.ts): " · " by default.
    separator?: string;
  },
): TrayHead {
  // Sessions the agent started read as sessions, except in the `sub` and `running` arms, which count
  // them with the subagents as the tray did before.
  const sessionsApart = arm === "kinds" || arm === "plain";
  const isRunningArm = arm === "running";
  let agents = 0;
  let sessions = 0;
  let waitingOnYou = 0;
  let commands = 0;
  // The commands by what they do (trayCommandKinds.ts), except in the `running` arm, which keeps the
  // one count it had before (Leo, 2026-11-03: "you can split up commands/waits/bg tasks/subagents").
  let kindCounts: [number, number, number, number, number, number, number] | undefined;
  for (let i = 0; i < items.length; i += 1) {
    const item = items[i]!;
    if (item.kind === "command") {
      commands += 1;
      if (!isRunningArm) {
        if (kindCounts === undefined) kindCounts = [0, 0, 0, 0, 0, 0, 0];
        kindCounts[COMMAND_KIND_INDEX[commandKind(item.command.command)]] += 1;
      }
    } else if (
      item.kind === "agent"
        ? subagentStatus(item.agent, waiting) === "waiting"
        : item.kind === "session" && item.session.state === "waiting"
    )
      waitingOnYou += 1;
    else if (item.kind === "session" && sessionsApart) sessions += 1;
    else agents += 1;
  }
  let text = "";
  const appendPart = (part: string) => {
    if (part.length > 0) text = text.length > 0 ? `${text}${separator}${part}` : part;
  };
  // Between turns too, the work is counted, never headed "Running in background" (Leo, 2026-11-23:
  // "there's no point in even saying it's running").
  if (agents > 0) appendPart(t("subagents.count", { n: agents }));
  if (sessions > 0) appendPart(t("turn.working.sessions", { n: sessions }));
  if (waitingOnYou > 0) appendPart(t("summary.subagents.waiting", { n: waitingOnYou }));
  if (isRunningArm) {
    if (commands > 0) appendPart(t("turn.working.commands", { n: commands }));
    return { text: text || t("summary.subagents"), failed: 0, marks: EMPTY_MARKS };
  }
  if (kindCounts !== undefined) {
    for (let i = 0; i < COMMAND_KINDS.length; i += 1) {
      const count = kindCounts[i]!;
      if (count > 0) appendPart(t(COMMAND_KIND_COUNT[COMMAND_KINDS[i]!], { n: count }));
    }
  }
  // What ended and stays in the list: done (a session whose turn ended is done), failed, and stopped
  // (cancelled or disconnected: the person or the link ended it), each counted apart.
  let done = 0;
  // Done lines that are not subagents (a chat the agent started, a finished command): with any, the
  // count says "2 done", never "2 subagents done".
  let doneOthers = 0;
  let failed = 0;
  let stopped = 0;
  for (let i = 0; i < finished.length; i += 1) {
    const item = finished[i]!;
    const status =
      item.kind === "agent"
        ? subagentStatus(item.agent, waiting)
        : item.kind === "session"
          ? item.session.state === "failed"
            ? "failed"
            : item.session.state === "idle"
              ? "done"
              : undefined
          : // A finished command that stays a while (trayLinger.ts); a silent turn is done.
            item.kind === "command"
            ? commandStatus(item.command)
            : "done";
    if (status === "failed") failed += 1;
    else if (status === "stopped") stopped += 1;
    else if (status === "done") {
      done += 1;
      if (item.kind === "command" || item.kind === "turn" || (item.kind === "session" && sessionsApart))
        doneOthers += 1;
    }
  }
  // All of what ended were subagents (or count as them): "1 subagent done"; a mix says "2 done".
  if (done > 0)
    appendPart(doneOthers === 0 ? t("subagents.allDone", { n: done }) : t("summary.subagents.done", { n: done }));
  // What the person or the link stopped, so a list of only those never heads as a bare "Subagents".
  if (stopped > 0) appendPart(t("summary.subagents.stopped", { n: stopped }));
  return {
    text: text || (failed > 0 ? "" : t("summary.subagents")),
    failed,
    marks: arm === "kinds" ? otherFamilies(items, chatHarness) : EMPTY_MARKS,
  };
}

/// The harnesses of the running work of another model family than the chat's (a Codex subagent or
/// session under a Claude chat), each family once.
function otherFamilies(items: readonly TrayItem[], chatHarness: string | undefined): readonly string[] {
  if (!chatHarness || items.length === 0) return EMPTY_MARKS;
  const own = harnessFamily(chatHarness);
  let seen0: string | undefined;
  let seen1: string | undefined;
  let marks: string[] | undefined;
  for (let i = 0; i < items.length; i += 1) {
    const item = items[i]!;
    const harness =
      item.kind === "agent"
        ? item.agent.harness
        : item.kind === "session" && (item.session.state !== "idle" || sessionRetry(item.session).kind === "retrying")
          ? item.session.harness
          : undefined;
    if (!harness) continue;
    const family = harnessFamily(harness);
    if (family === own || family === seen0 || family === seen1) continue;
    if (marks === undefined) {
      seen0 = family;
      marks = [harness];
    } else {
      if (marks.length === 1) seen1 = family;
      marks.push(harness);
      if (marks.length === MAX_MARKS) break;
    }
  }
  return marks ?? EMPTY_MARKS;
}

/// One kind in the header's `kinds` arm (trayFoldHead.experiment.ts): its mark, its count in words and
/// the items it counts, so hovering the mark names them (Leo, 2026-11-21, on the open header's "1
/// message · 1 wait": it "almost makes more sense to have at baseline", folded too, its icons "like
/// before" to hover across).
export type TrayHeadPart = {
  key: string;
  /// The kind's mark: a command kind's (trayCommandKinds.ts), a subagent's, a session's, a state's.
  icon: string;
  /// Its count in words ("1 wait", "2 subagents").
  text: string;
  /// What it counts, in list order; the hover names them.
  items: readonly TrayItem[];
  /// A failed count draws in the danger colour, what waits on the person in its tone.
  tone?: "failed" | "waiting";
  /// The tally arm: the subagents' harness, whose mark this part draws (one part per family).
  harness?: string;
  /// Its richest words when they differ from `text` (the `groups` arm's "2 tasks in background").
  long?: string;
};

/// The header's kinds, in the order `trayHead` counts them: what runs (subagents, sessions, what waits
/// on the person, the commands by kind), then what ended (done, stopped, failed). Computed when the
/// tray's lists change, never per tick.
export function trayHeadParts(
  t: Translate,
  {
    items,
    finished,
    waiting,
  }: {
    items: readonly TrayItem[];
    finished: readonly TrayItem[];
    waiting: ReadonlySet<string>;
  },
  /// The tally arm (trayFoldHead.experiment.ts): subagents counted per harness family, and what ended
  /// counted only when it needs the person (failed); done and stopped need nothing, so they go.
  tally = false,
  chatHarness?: string,
): readonly TrayHeadPart[] {
  let agents: TrayItem[] | undefined;
  let sessions: TrayItem[] | undefined;
  let waits: TrayItem[] | undefined;
  let byKind: (TrayItem[] | undefined)[] | undefined;
  for (let i = 0; i < items.length; i += 1) {
    const item = items[i]!;
    if (item.kind === "command") {
      const idx = COMMAND_KIND_INDEX[commandKind(item.command.command)];
      if (byKind === undefined) byKind = [undefined, undefined, undefined, undefined, undefined, undefined, undefined];
      const list = byKind[idx];
      if (list) list.push(item);
      else byKind[idx] = [item];
    } else if (
      item.kind === "agent"
        ? subagentStatus(item.agent, waiting) === "waiting"
        : item.kind === "session" && item.session.state === "waiting"
    ) {
      if (waits === undefined) waits = [item];
      else waits.push(item);
    } else if (item.kind === "session") {
      if (sessions === undefined) sessions = [item];
      else sessions.push(item);
    } else {
      if (agents === undefined) agents = [item];
      else agents.push(item);
    }
  }
  let done: TrayItem[] | undefined;
  let stopped: TrayItem[] | undefined;
  let failed: TrayItem[] | undefined;
  let doneOthers = false;
  for (let i = 0; i < finished.length; i += 1) {
    const item = finished[i]!;
    const status =
      item.kind === "agent"
        ? subagentStatus(item.agent, waiting)
        : item.kind === "session"
          ? item.session.state === "failed"
            ? "failed"
            : item.session.state === "idle"
              ? "done"
              : undefined
          : item.kind === "command"
            ? commandStatus(item.command)
            : "done";
    if (status === "failed") {
      if (failed === undefined) failed = [item];
      else failed.push(item);
    } else if (!tally) {
      if (status === "stopped") {
        if (stopped === undefined) stopped = [item];
        else stopped.push(item);
      } else if (status === "done") {
        if (done === undefined) done = [item];
        else done.push(item);
        if (item.kind !== "agent") doneOthers = true;
      }
    }
  }
  const parts: TrayHeadPart[] = [];
  if (agents !== undefined) {
    if (tally) {
      // One part per harness family, in the order each first appears (the longest-running first).
      if (agents.length === 1) {
        const only = agents[0]!;
        const harness = only.kind === "agent" ? (only.agent.harness ?? chatHarness) : chatHarness;
        const family = harness ? harnessFamily(harness) : "";
        const part: TrayHeadPart = {
          key: `agents:${family}`,
          icon: SUBAGENT_ICON,
          text: t("subagents.count", { n: 1 }),
          items: agents,
        };
        if (harness) part.harness = harness;
        parts.push(part);
      } else {
        const families = new Map<string, { harness: string | undefined; list: TrayItem[] }>();
        for (let i = 0; i < agents.length; i += 1) {
          const item = agents[i]!;
          const harness = item.kind === "agent" ? (item.agent.harness ?? chatHarness) : chatHarness;
          const family = harness ? harnessFamily(harness) : "";
          const entry = families.get(family);
          if (entry) entry.list.push(item);
          else families.set(family, { harness, list: [item] });
        }
        for (const [family, { harness, list }] of families) {
          const part: TrayHeadPart = {
            key: `agents:${family}`,
            icon: SUBAGENT_ICON,
            text: t("subagents.count", { n: list.length }),
            items: list,
          };
          if (harness) part.harness = harness;
          parts.push(part);
        }
      }
    } else {
      parts.push({
        key: "agents",
        icon: SUBAGENT_ICON,
        text: t("subagents.count", { n: agents.length }),
        items: agents,
      });
    }
  }
  if (sessions !== undefined) {
    parts.push({
      key: "sessions",
      icon: "agent.session",
      text: t("turn.working.sessions", { n: sessions.length }),
      items: sessions,
    });
  }
  if (waits !== undefined) {
    parts.push({
      key: "waiting",
      icon: "status.needsinput",
      text: t("summary.subagents.waiting", { n: waits.length }),
      items: waits,
      tone: "waiting",
    });
  }
  if (byKind !== undefined) {
    for (let i = 0; i < COMMAND_KINDS.length; i += 1) {
      const list = byKind[i];
      if (list !== undefined) {
        const kind = COMMAND_KINDS[i]!;
        parts.push({
          key: kind,
          icon: COMMAND_KIND_ICON[kind],
          text: t(COMMAND_KIND_COUNT[kind], { n: list.length }),
          items: list,
        });
      }
    }
  }
  if (tally) {
    if (failed !== undefined) {
      parts.push({
        key: "failed",
        icon: "status.failure",
        text: t("summary.subagents.failed", { n: failed.length }),
        items: failed,
        tone: "failed",
      });
    }
    return parts;
  }
  if (done !== undefined) {
    parts.push({
      key: "done",
      icon: "status.complete",
      text: doneOthers ? t("summary.subagents.done", { n: done.length }) : t("subagents.allDone", { n: done.length }),
      items: done,
    });
  }
  if (stopped !== undefined) {
    parts.push({
      key: "stopped",
      icon: "task.status.canceled",
      text: t("summary.subagents.stopped", { n: stopped.length }),
      items: stopped,
    });
  }
  if (failed !== undefined) {
    parts.push({
      key: "failed",
      icon: "status.failure",
      text: t("summary.subagents.failed", { n: failed.length }),
      items: failed,
      tone: "failed",
    });
  }
  return parts;
}

/// A subagent's mark when the header draws no harness logo for it (agentIdentityModel.ts).
const SUBAGENT_ICON = "task.ai";

/// One kind's words in the `summary` arm's steps (trayFoldHead.experiment.ts; Leo, 2026-11-23: "x
/// subagents running y commands running etc with full text when you have space and it gradually
/// shrinks when there is none"): long ("2 subagents running"), short ("2 subagents") and the number
/// alone, drawn by its mark. A state kind (waiting, failed) is its state already, so its long form is
/// its short one. A reader always hears the long form.
export type TrayHeadForms = { long: string; short: string; count: string };

export function trayHeadForms(t: Translate, part: TrayHeadPart): TrayHeadForms {
  const short = part.text;
  const n = part.items.length;
  const long = part.long ? part.long : part.tone ? short : t("tray.summary.kindRunning", { kind: short });
  return { long, short, count: String(n) };
}

/// The `groups` arm's two kinds (trayFoldHead.experiment.ts; Leo, 2026-11-24 00:18Z: "the background
/// command type delineation was my doing anyways. the simplest view is just... subagents. other
/// background things. boom. waits, etc, they're just normal tool calls that are backgrounded instead of
/// dozesns of possible different buttons"): the subagents (and the sessions the agent started, chats
/// that run beside it), then every other backgrounded tool call (commands, waits, monitors, servers),
/// whatever it does. The lines under the header keep each item's own mark. Only state that needs the
/// person follows them: what waits on them and what failed. Done and stopped need nothing, so the
/// header drops them, as the `tally` arm does. Computed when the tray's lists change, never per tick.
export function trayHeadGroups(
  t: Translate,
  {
    items,
    finished,
    waiting,
  }: {
    items: readonly TrayItem[];
    finished: readonly TrayItem[];
    waiting: ReadonlySet<string>;
  },
  chatHarness?: string,
): readonly TrayHeadPart[] {
  let agents: TrayItem[] | undefined;
  let background: TrayItem[] | undefined;
  let waits: TrayItem[] | undefined;
  for (let i = 0; i < items.length; i += 1) {
    const item = items[i]!;
    if (item.kind === "command" || item.kind === "turn") {
      if (background === undefined) background = [item];
      else background.push(item);
    } else if (
      item.kind === "agent" ? subagentStatus(item.agent, waiting) === "waiting" : item.session.state === "waiting"
    ) {
      if (waits === undefined) waits = [item];
      else waits.push(item);
    } else {
      if (agents === undefined) agents = [item];
      else agents.push(item);
    }
  }
  let failed: TrayItem[] | undefined;
  for (let i = 0; i < finished.length; i += 1) {
    const item = finished[i]!;
    const isFailed =
      item.kind === "agent"
        ? subagentStatus(item.agent, waiting) === "failed"
        : item.kind === "session"
          ? item.session.state === "failed"
          : item.kind === "command" && commandStatus(item.command) === "failed";
    if (isFailed) {
      if (failed === undefined) failed = [item];
      else failed.push(item);
    }
  }
  const parts: TrayHeadPart[] = [];
  if (agents !== undefined) {
    // The group draws the harness most of its subagents run on (the chat's own on a tie).
    let harness: string | undefined;
    if (agents.length === 1) {
      const only = agents[0]!;
      harness =
        (only.kind === "agent" ? only.agent.harness : only.kind === "session" ? only.session.harness : undefined) ??
        chatHarness;
    } else {
      const byFamily = new Map<string, { harness: string; n: number }>();
      for (let i = 0; i < agents.length; i += 1) {
        const item = agents[i]!;
        const own =
          (item.kind === "agent" ? item.agent.harness : item.kind === "session" ? item.session.harness : undefined) ??
          chatHarness;
        if (!own) continue;
        const family = harnessFamily(own);
        const entry = byFamily.get(family);
        if (entry) entry.n += 1;
        else byFamily.set(family, { harness: own, n: 1 });
      }
      const chatFamily = chatHarness ? harnessFamily(chatHarness) : undefined;
      let most = 0;
      for (const [family, entry] of byFamily)
        if (entry.n > most || (entry.n === most && family === chatFamily)) {
          harness = entry.harness;
          most = entry.n;
        }
    }
    const agentsText = t("subagents.count", { n: agents.length });
    const part: TrayHeadPart = {
      key: "agents",
      icon: SUBAGENT_ICON,
      text: agentsText,
      // Running needs no word: the group is what runs.
      long: agentsText,
      items: agents,
    };
    if (harness) part.harness = harness;
    parts.push(part);
  }
  if (background !== undefined) {
    const tasks = t(background.length === 1 ? "backgroundTasks.tasks.one" : "backgroundTasks.tasks.other", {
      n: background.length,
    });
    parts.push({
      key: "background",
      icon: BACKGROUND_ICON,
      text: tasks,
      long: t("tray.summary.inBackground", { kind: tasks }),
      items: background,
    });
  }
  if (waits !== undefined)
    parts.push({
      key: "waiting",
      icon: "status.needsinput",
      text: t("summary.subagents.waiting", { n: waits.length }),
      items: waits,
      tone: "waiting",
    });
  if (failed !== undefined)
    parts.push({
      key: "failed",
      icon: "status.failure",
      text: t("summary.subagents.failed", { n: failed.length }),
      items: failed,
      tone: "failed",
    });
  return parts;
}

/// The background group's mark: a command's, since every item it counts is a backgrounded tool call.
const BACKGROUND_ICON = "terminal";

/// The `line` header (the default; Leo, 2026-11-25: "like claude code just has this and they tuck it at
/// the very bottom of the transcript after the latest message"): one muted sentence in plain words,
/// "10 subagents working, 2 background commands running", as Claude Code's line reads. Each part is
/// left out at 0; what waits on the person and what failed follow, since they need a look. What just
/// ended says how it ended ("1 subagent finished" or "1 subagent stopped"), running or not, as long
/// as its line lingers: the hat is where a background task's completion shows, not the transcript,
/// and it leaves with the lines (trayLinger.ts).
/// Empty when there is nothing to say. Computed when the tray's lists change, never per tick.
export type TrayHeadLineInput = {
  items: readonly TrayItem[];
  finished: readonly TrayItem[];
  waiting: ReadonlySet<string>;
};

export function trayHeadLine(t: Translate, input: TrayHeadLineInput): string {
  const parts = trayHeadLineParts(t, input);
  let line = "";
  for (let i = 0; i < parts.length; i += 1) {
    const text = parts[i]!.text;
    line = line ? t("tray.line.join", { first: line, rest: text }) : text;
  }
  return line;
}

/// One phrase of the one line. `agents` lists the subagents and started chats a subagent phrase
/// counts ("3 subagents working", "1 subagent finished"), so a click on those words reaches them
/// (`subagentWordsClick`); other phrases list none.
export type TrayHeadLinePart = {
  text: string;
  agents?: readonly TrayItem[];
};

/// The one line's phrases in order, each left out at 0 (`trayHeadLine` joins them).
export function trayHeadLineParts(
  t: Translate,
  { items, finished, waiting }: TrayHeadLineInput,
): readonly TrayHeadLinePart[] {
  let agents: TrayItem[] | undefined;
  let commands = 0;
  let waits = 0;
  for (let i = 0; i < items.length; i += 1) {
    const item = items[i]!;
    // A silent turn is only ever a finished line (runningTray.ts), and the line names none.
    if (item.kind === "turn") continue;
    if (item.kind === "command") commands += 1;
    else if (
      item.kind === "agent" ? subagentStatus(item.agent, waiting) === "waiting" : item.session.state === "waiting"
    )
      waits += 1;
    else {
      if (agents === undefined) agents = [item];
      else agents.push(item);
    }
  }
  let failed = 0;
  let agentsDone: TrayItem[] | undefined;
  let commandsDone = 0;
  let agentsStopped: TrayItem[] | undefined;
  let commandsStopped = 0;
  for (let i = 0; i < finished.length; i += 1) {
    const item = finished[i]!;
    if (item.kind === "turn") continue;
    const state =
      item.kind === "agent"
        ? subagentStatus(item.agent, waiting)
        : item.kind === "session"
          ? item.session.state === "failed"
            ? "failed"
            : "done"
          : commandStatus(item.command);
    if (state === "failed") failed += 1;
    else if (state === "stopped") {
      if (item.kind === "command") commandsStopped += 1;
      else if (agentsStopped === undefined) agentsStopped = [item];
      else agentsStopped.push(item);
    } else if (item.kind === "command") commandsDone += 1;
    else if (agentsDone === undefined) agentsDone = [item];
    else agentsDone.push(item);
  }
  const parts: TrayHeadLinePart[] = [];
  if (agents !== undefined) parts.push({ text: t("tray.line.subagents", { n: agents.length }), agents });
  if (commands > 0) parts.push({ text: t("tray.line.commands", { n: commands }) });
  // What ended counts while something still runs too: its line is still listed under the header,
  // so the header's counts and the hat's lines agree (cmux#65782: "4 background commands running"
  // over five lines, the fifth a finished subagent). Cancelled or disconnected items say stopped,
  // never finished, matching the crown's stopped glyph (SubagentTray.tsx).
  if (agentsDone !== undefined)
    parts.push({ text: t("tray.line.subagentsDone", { n: agentsDone.length }), agents: agentsDone });
  if (commandsDone > 0) parts.push({ text: t("tray.line.commandsDone", { n: commandsDone }) });
  if (agentsStopped !== undefined)
    parts.push({ text: t("tray.line.subagentsStopped", { n: agentsStopped.length }), agents: agentsStopped });
  if (commandsStopped > 0) parts.push({ text: t("tray.line.commandsStopped", { n: commandsStopped }) });
  if (waits > 0) parts.push({ text: t("summary.subagents.waiting", { n: waits }) });
  if (failed > 0) parts.push({ text: t("summary.subagents.failed", { n: failed }) });
  return parts;
}

/// Marks a phrase's place in the joined line; no translation carries it.
const PART_MARK = "\u0000";

/// The one line cut around its subagent words (Leo, 2026-12-14: "still cant see subagent
/// transcripts"): `words` is the first phrase that names subagents, the running ones before what
/// ended, and `agents` the subagents it counts. The join is the locale's (`tray.line.join`), so the
/// cut finds the phrase by a mark joined in its place, never by searching the text. No subagent
/// phrase: all of the line is `before`.
export function trayHeadLineSplit(
  t: Translate,
  input: TrayHeadLineInput,
): { before: string; words: string; after: string; agents: readonly TrayItem[] } {
  const parts = trayHeadLineParts(t, input);
  let at = -1;
  for (let i = 0; i < parts.length; i += 1) {
    const partAgents = parts[i]!.agents;
    if (partAgents !== undefined && partAgents.length > 0) {
      at = i;
      break;
    }
  }
  if (at < 0) {
    let before = "";
    for (let i = 0; i < parts.length; i += 1) {
      const text = parts[i]!.text;
      before = before ? t("tray.line.join", { first: before, rest: text }) : text;
    }
    return { before, words: "", after: "", agents: EMPTY_ITEMS };
  }
  const named = parts[at]!;
  let marked = "";
  for (let i = 0; i < parts.length; i += 1) {
    const piece = i === at ? PART_MARK : parts[i]!.text;
    marked = marked ? t("tray.line.join", { first: marked, rest: piece }) : piece;
  }
  const cut = marked.indexOf(PART_MARK);
  return {
    before: marked.slice(0, cut),
    words: named.text,
    after: marked.slice(cut + PART_MARK.length),
    agents: named.agents ?? EMPTY_ITEMS,
  };
}
