// What a background turn's line opens to when it has no rows of its own to show (Leo, 2026-11-21:
// "background tasks not expandable. even if they're denoting completion, why shouldn't they get the
// same treatment?"). The line "Background task finished: bg-53568892f4dd" named a task and opened
// nothing: in the default look its turn's rows already draw where they ran
// (backgroundTurnLook.experiment.ts), so the line had no rows to fold. It now opens as a command row
// opens, to the task itself: its command, how it ended and the last lines it printed.
//
// From what the line already has (the turn's cause and source, direct.ts `backgroundSource`) and what
// it can read: an acpmux task named by its `bg-…` id (`_acpmux/bg/output`, its record and the end of
// its output), else the process the turn's starting call ran (`_acpmux/process/list` and `tail`,
// backgroundTaskOutput.ts). One read per task, kept, so an open, a remount and a scroll back read once.
import { useCallback, useContext, useEffect, useRef, useState } from "react";
import type { AcpmuxBackgroundTurn } from "../model";
import {
  BACKGROUND_TAIL_BYTES,
  BackgroundTaskOutputContext,
  prefetchBackgroundTaskOutput,
  tailLines,
  tailText,
  type BackgroundTaskOutputReader,
  type BackgroundTaskOutputSource,
} from "./backgroundTaskOutput";

/// An acpmux background task's id as its notices name it ("Background task finished: bg-5356…").
const TASK_ID = /\bbg-[0-9a-f]{6,}\b/i;
const TRAILING_NEWLINE_RE = /\n$/;

function matchTaskId(text: string | undefined): string | undefined {
  if (!text) return undefined;
  const match = TASK_ID.exec(text);
  return match ? match[0] : undefined;
}

/// The `bg-…` task a turn answered, from its notice's own words or its line's label.
export function backgroundTurnTaskId(turn: AcpmuxBackgroundTurn, label?: string): string | undefined {
  return (
    matchTaskId(turn.cause?.summary) ??
    matchTaskId(label) ??
    matchTaskId(turn.reason) ??
    matchTaskId(turn.source?.command)
  );
}

/// What an opened line shows: the command as typed, how it ended, and the end of its output.
export type BackgroundTurnTask = {
  command?: string;
  description?: string;
  /// The task's end: `exited`, `failed`, `stopped`, `killed`, `lost`, or the notice's own status.
  state?: string;
  exitCode?: number;
  output?: string;
  /// `output` starts after the beginning of what the task printed.
  cut?: boolean;
  /// Milliseconds it ran, when its record has both ends.
  tookMs?: number;
};

/// Whether a line has something to open to: a task it can name or read.
export function backgroundTurnOpensTask(turn: AcpmuxBackgroundTurn, label?: string): boolean {
  if (turn.running) return false;
  return Boolean(backgroundTurnTaskId(turn, label) || turn.cause?.origin || turn.source?.command);
}

/// What the line knows without a read: its source's command and its notice's status.
export function backgroundTurnTaskKnown(turn: AcpmuxBackgroundTurn): BackgroundTurnTask {
  const out: BackgroundTurnTask = {};
  if (turn.source?.command) out.command = turn.source.command;
  if (turn.cause?.status) out.state = turn.cause.status;
  return out;
}

/// One `_acpmux/bg/output` reply as what a line shows.
export function taskFromBgOutput(reply: unknown): BackgroundTurnTask {
  const raw = (reply ?? {}) as Record<string, unknown>;
  // Its bytes (`data`), else the text acpmux decoded for it (`text`, then the record's `tail`).
  const plain = typeof raw.text === "string" ? raw.text : typeof raw.tail === "string" ? raw.tail : undefined;
  const text =
    tailText(reply) ??
    (plain ? { output: plain, cut: typeof raw.fromByte === "number" && raw.fromByte > 0 } : undefined);
  const started = typeof raw.startedAt === "number" ? raw.startedAt : undefined;
  const ended = typeof raw.endedAt === "number" ? raw.endedAt : undefined;
  const out: BackgroundTurnTask = {};
  if (typeof raw.command === "string" && raw.command) out.command = raw.command;
  if (typeof raw.description === "string" && raw.description) out.description = raw.description;
  if (typeof raw.state === "string") out.state = raw.state;
  if (Number.isInteger(raw.exitCode)) out.exitCode = raw.exitCode as number;
  if (text?.output) {
    out.output = text.output;
    out.cut = text.cut;
  }
  if (started !== undefined && ended !== undefined && ended >= started) out.tookMs = ended - started;
  return out;
}

const READS_KEPT = 128;
const reads = new WeakMap<BackgroundTaskOutputSource, Map<string, Promise<BackgroundTurnTask>>>();

/// Reads the task a line names, once per chat and task (the newest READS_KEPT kept).
export function readBackgroundTurnTask(
  reader: BackgroundTaskOutputReader,
  turn: AcpmuxBackgroundTurn,
  label?: string,
): Promise<BackgroundTurnTask> | undefined {
  const id = backgroundTurnTaskId(turn, label);
  const origin = turn.cause?.origin;
  const key = `${reader.sessionId}\u0000${id ?? origin ?? ""}`;
  if (!id && !origin) return undefined;
  let kept = reads.get(reader.source);
  if (!kept) reads.set(reader.source, (kept = new Map()));
  const hit = kept.get(key);
  if (hit) {
    kept.delete(key);
    kept.set(key, hit);
    return hit;
  }
  const known = backgroundTurnTaskKnown(turn);
  const tailTask = reader.source.tailTask;
  const read: Promise<BackgroundTurnTask> =
    id && tailTask
      ? tailTask(id, BACKGROUND_TAIL_BYTES).then((reply) => ({ ...known, ...taskFromBgOutput(reply) }))
      : prefetchBackgroundTaskOutput(reader, origin!).then((output) => {
          const merged: BackgroundTurnTask = { ...known };
          if (output.exitCode !== undefined) merged.exitCode = output.exitCode;
          if (output.output) {
            merged.output = output.output;
            merged.cut = output.cut;
          }
          return merged;
        });
  const settled = read.catch(() => {
    kept.delete(key);
    return known;
  });
  kept.set(key, settled);
  if (kept.size > READS_KEPT) kept.delete(kept.keys().next().value!);
  return settled;
}

/// The task a line names: what it knows at once, then the read once it answers. `request` starts the
/// read (a hover, a focus, a press) and resolves when it has answered.
export function useBackgroundTurnTask(
  turn: AcpmuxBackgroundTurn,
  label: string | undefined,
  wanted: boolean,
): { task: BackgroundTurnTask; settled: boolean; request: () => Promise<BackgroundTurnTask> | undefined } {
  const reader = useContext(BackgroundTaskOutputContext);
  const [read, setRead] = useState<BackgroundTurnTask | undefined>(undefined);
  const live = useRef(true);
  useEffect(() => {
    live.current = true;
    return () => {
      live.current = false;
    };
  }, []);
  const request = useCallback(() => {
    if (!reader) return undefined;
    const pending = readBackgroundTurnTask(reader, turn, label);
    void pending?.then((task) => {
      if (live.current) setRead(task);
    });
    return pending;
  }, [reader, turn, label]);
  useEffect(() => {
    if (wanted && read === undefined) void request();
  }, [wanted, read, request]);
  return { task: read ?? backgroundTurnTaskKnown(turn), settled: read !== undefined || !reader, request };
}

/// How many printed lines an opened line shows: the end of the output, all of it in sight. The card
/// holds eight lines before it scrolls (conversation.css `.cv-shell__body[data-preview="cut"]`) and
/// only a live one follows its end, so a finished task's tail fits under the cut mark unscrolled.
export const BACKGROUND_TURN_TAIL_LINES = 7;

/// What the opened line's command card draws: the command, the last lines, the exit when it failed
/// (ShellBlock draws a non-zero one) and, otherwise, how it ended in a word (`ended`, a state key).
export function backgroundTurnTaskCard(task: BackgroundTurnTask): {
  command?: string;
  output?: string;
  cut: boolean;
  exitCode?: number;
  ended?: "completed" | "failed" | "stopped";
} {
  const whole = task.output?.replace(TRAILING_NEWLINE_RE, "");
  const output = tailLines(whole, BACKGROUND_TURN_TAIL_LINES);
  const failed = task.exitCode !== undefined && task.exitCode !== 0;
  const ended =
    task.state === "exited" || task.state === "completed"
      ? "completed"
      : task.state === "failed" || task.state === "lost"
        ? "failed"
        : task.state === "stopped" || task.state === "killed"
          ? "stopped"
          : undefined;
  const card: {
    command?: string;
    output?: string;
    cut: boolean;
    exitCode?: number;
    ended?: "completed" | "failed" | "stopped";
  } = {
    cut: Boolean(task.cut || (output !== undefined && output !== whole)),
  };
  if (task.command) card.command = task.command;
  if (output) card.output = output;
  if (task.exitCode !== undefined) card.exitCode = task.exitCode;
  if (ended && !failed) card.ended = ended;
  return card;
}
