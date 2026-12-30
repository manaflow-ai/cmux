// What an opened background task note shows beyond its own event (BackgroundTaskNote.tsx): the end
// of what the task printed and, when the harness reported one, its exit code. Both come from
// acpmux's process registry (cmux-tui/crates/acpmux/docs/background-processes.md):
// `_acpmux/process/list {sessionId}` finds the process the note's tool call started, and
// `_acpmux/process/tail` reads the end of its output file. Live previews poll only while their row
// is expanded; closing, unmounting, or the row leaving the live list stops and cleans up the timer.
// The registry serves only this Mac's clients and keeps output for Claude Code's shells only.
import { utf8Decoder } from "../../../ui/utf8";
import { createContext, useCallback, useContext, useEffect, useRef, useState } from "react";
import { visibleInterval } from "../../../ui/pageClock";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { stripAnsi } from "./toolOutputModel";
import { useKept } from "../session-info/keptValue";

/// How much of the end of a task's output an opened note reads.
export const BACKGROUND_TAIL_BYTES = 16 * 1024;

export type BackgroundTaskOutput = {
  /// The end of what the task printed (colour codes kept; ShellBlock strips them), when known.
  output?: string;
  /// Whether `output` starts after the beginning of what it printed.
  cut?: boolean;
  exitCode?: number;
  running?: boolean;
  /// acpmux keeps no output for this process (a Codex one): nothing to show is not "nothing printed".
  unavailable?: boolean;
  /// The read failed (the daemon did not answer): nothing is known yet, so an open reads again.
  unread?: boolean;
};

/// The bounded view shown in an expanded tray row. Keeping this at the render edge means a
/// completed process can retain its full tail in the reader without growing the row indefinitely.
const CRLF_RE = /\r\n/g;

export function tailLines(output: string | undefined, maxLines = 10): string | undefined {
  if (!output || maxLines <= 0) return undefined;
  const clean = stripAnsi(output);
  let end = clean.length;
  while (end > 0 && clean.charCodeAt(end - 1) === 10) {
    end -= 1;
    if (end > 0 && clean.charCodeAt(end - 1) === 13) end -= 1;
  }
  if (end === 0) return "";
  const limit = Math.trunc(maxLines);
  let start = 0;
  if (limit > 0) {
    let cursor = end;
    let kept = 0;
    while (kept < limit && cursor > 0) {
      const nl = clean.lastIndexOf("\n", cursor - 1);
      kept += 1;
      if (nl < 0) {
        start = 0;
        break;
      }
      if (kept === limit) {
        start = nl + 1;
        break;
      }
      cursor = nl;
    }
  }
  const slice = clean.slice(start, end);
  return slice.includes("\r\n") ? slice.replace(CRLF_RE, "\n") : slice;
}

/// What the pane's acpmux client offers for a chat's background processes.
export type BackgroundTaskOutputSource = {
  listProcesses(sessionId: string): Promise<unknown>;
  tailProcess(processId: string, maxBytes: number): Promise<unknown>;
  /// The end of an acpmux background task's output and its record (`_acpmux/bg/output`), by its
  /// `bg-…` id: what a "Background task finished: bg-…" line opens to (backgroundTurnTask.ts).
  tailTask?(taskId: string, maxBytes: number): Promise<unknown>;
};

/// The source and the chat it reads for; none outside the app's pane (tests, the gallery's preview).
export type BackgroundTaskOutputReader = { source: BackgroundTaskOutputSource; sessionId: string };

export const BackgroundTaskOutputContext = createContext<BackgroundTaskOutputReader | undefined>(undefined);

/// The registry's record for the process tool call `toolCallId` started, from a `process/list` reply.
function processFor(
  reply: unknown,
  toolCallId?: string,
  processId?: string,
): { id: string; exitCode?: number; codex: boolean; running: boolean } | undefined {
  const list = (reply as { processes?: unknown } | undefined)?.processes;
  if (!Array.isArray(list)) return undefined;
  // The newest one: an adapter that numbers calls per process can reuse an id (cx-jzhka).
  for (let index = list.length - 1; index >= 0; index -= 1) {
    const raw = (list[index] ?? {}) as Record<string, unknown>;
    const matches =
      processId !== undefined ? raw.id === processId : toolCallId !== undefined && raw.toolCallId === toolCallId;
    if (!matches) continue;
    if (typeof raw.id !== "string" || !raw.id) continue;
    const found: { id: string; exitCode?: number; codex: boolean; running: boolean } = {
      id: raw.id,
      // A task acpmux's daemon runs keeps its output in acpmux's own spool, whatever the chat's
      // harness (acpmux hub/bg_registry.rs): only a Codex harness's own process has none.
      codex: raw.harness === "codex" && raw.daemonTask !== true,
      running: raw.state === "running",
    };
    if (Number.isInteger(raw.exitCode)) found.exitCode = raw.exitCode as number;
    return found;
  }
  return undefined;
}

/// A `process/tail` reply's bytes as text, from the first whole line when the read starts after
/// the file's beginning (its first line may be cut mid-way, a character included).
export function tailText(reply: unknown): { output: string; cut: boolean } | undefined {
  const raw = (reply ?? {}) as { data?: unknown; fromByte?: unknown };
  if (typeof raw.data !== "string") return undefined;
  let text: string;
  try {
    const binary = atob(raw.data);
    const bytes = new Uint8Array(binary.length);
    for (let i = 0; i < binary.length; i += 1) bytes[i] = binary.charCodeAt(i);
    text = utf8Decoder.decode(bytes);
  } catch {
    return undefined;
  }
  const cut = typeof raw.fromByte === "number" && raw.fromByte > 0;
  if (cut) {
    const line = text.indexOf("\n");
    text = line < 0 ? text : text.slice(line + 1);
  }
  return { output: text, cut };
}

/// What `reader` knows of the background task tool call `toolCallId` started.
export async function readBackgroundTaskOutput(
  reader: BackgroundTaskOutputReader,
  toolCallId?: string,
  processId?: string,
): Promise<BackgroundTaskOutput> {
  const process = processFor(await reader.source.listProcesses(reader.sessionId), toolCallId, processId);
  if (!process) return {};
  const result: BackgroundTaskOutput = {};
  if (process.exitCode !== undefined) result.exitCode = process.exitCode;
  if (process.running) result.running = true;
  // acpmux keeps no output for a Codex process yet; it refuses the read.
  if (process.codex) {
    result.unavailable = true;
    return result;
  }
  const tail = tailText(await reader.source.tailProcess(process.id, BACKGROUND_TAIL_BYTES));
  if (tail && tail.output) {
    result.output = tail.output;
    result.cut = tail.cut;
  }
  return result;
}

/// Reads of finished tasks, per registry source and chat: a note's output is final once its task
/// ended, so one read serves every open, remount and scroll back. The newest READS_KEPT are kept
/// (memory stays flat however long the chat); a read that failed, or found the process still
/// running (its end not written yet), is dropped once answered so the next ask reads again; either
/// answer leaves the note unsettled, so its click asks again.
const READS_KEPT = 128;
type Read = { promise: Promise<BackgroundTaskOutput>; output?: BackgroundTaskOutput };
const reads = new WeakMap<BackgroundTaskOutputSource, Map<string, Read>>();
const readKey = (reader: BackgroundTaskOutputReader, toolCallId: string) => `${reader.sessionId}\u0000${toolCallId}`;

/// The kept read of `toolCallId`'s task, once it answered.
function settledRead(reader: BackgroundTaskOutputReader, toolCallId: string): BackgroundTaskOutput | undefined {
  return reads.get(reader.source)?.get(readKey(reader, toolCallId))?.output;
}

/// Starts reading the finished task `toolCallId` started, unless a read of it is kept or under way,
/// and returns that read. At most one read per task is in flight.
export function prefetchBackgroundTaskOutput(
  reader: BackgroundTaskOutputReader,
  toolCallId: string,
): Promise<BackgroundTaskOutput> {
  let kept = reads.get(reader.source);
  if (!kept) reads.set(reader.source, (kept = new Map()));
  const key = readKey(reader, toolCallId);
  const hit = kept.get(key);
  if (hit) {
    // The newest asked goes last, so the oldest is the one dropped.
    kept.delete(key);
    kept.set(key, hit);
    return hit.promise;
  }
  const read: Read = {
    promise: readBackgroundTaskOutput(reader, toolCallId).then(
      (output) => {
        read.output = output;
        if (output.running && kept.get(key) === read) kept.delete(key);
        return output;
      },
      () => {
        if (kept.get(key) === read) kept.delete(key);
        return (read.output = { unread: true });
      },
    ),
  };
  kept.set(key, read);
  if (kept.size > READS_KEPT) kept.delete(kept.keys().next().value!);
  return read.promise;
}

/// How long a note must stay drawn before it reads its task (a fast scroll past reads nothing).
export const BACKGROUND_PREFETCH_DELAY_MS = 150;
/// The first wait before a drawn note reads again a read that failed or found its task running; it
/// doubles each time (0.5, 1, 2, 4, 8 s), and a note reads again at most BACKGROUND_REREAD_LIMIT times
/// (a task that never ends reads a bounded number of times however long its note stays drawn).
export const BACKGROUND_REREAD_MS = 500;
export const BACKGROUND_REREAD_LIMIT = 5;

export type BackgroundTaskRead = {
  output: BackgroundTaskOutput;
  /// The read answered (or there is nothing to read: no reader, no tool call): an open draws its
  /// final content now.
  settled: boolean;
  /// Reads now if no read is kept or under way; the read, or undefined when there is nothing to read.
  request: () => Promise<BackgroundTaskOutput> | undefined;
};

/// What the registry knows of a finished task, read ahead of the reader's click: once the note has
/// been drawn for BACKGROUND_PREFETCH_DELAY_MS while `wanted`, or at once on `request` (a hover, a
/// focus, a press). A kept read draws on the first render, so a note opens to its final card in
/// one step (Leo, 2026-11-09: "slow and bad loading state here :(").
export function useBackgroundTaskOutput(toolCallId: string, wanted: boolean): BackgroundTaskRead {
  const reader = useContext(BackgroundTaskOutputContext);
  const key = reader && toolCallId ? readKey(reader, toolCallId) : "";
  const [answered, setAnswered] = useState<{ key: string; output: BackgroundTaskOutput } | undefined>(undefined);
  const kept = reader && toolCallId ? settledRead(reader, toolCallId) : undefined;
  const output = kept ?? (answered?.key === key ? answered.output : undefined);
  const live = useRef(true);
  useEffect(() => {
    live.current = true;
    return () => {
      live.current = false;
    };
  }, []);
  const request = useCallback(() => {
    if (!reader || !toolCallId) return undefined;
    const read = prefetchBackgroundTaskOutput(reader, toolCallId);
    void read.then((value) => {
      if (live.current) setAnswered({ key, output: value });
    });
    return read;
  }, [reader, toolCallId, key]);
  const missing = output === undefined && Boolean(key);
  // A read that failed (a daemon too busy to answer) or found the task still running is read again
  // while the note stays drawn, after a backoff, so the reader's click finds it answered. Before,
  // only the click read again; on a busy daemon that read outlasted the click's hold, so the note
  // opened to its stub and grew into the card when the read came (Leo, 11-28 frames: "3 background
  // tasks finished", a note opening in two stages).
  const unsettled = Boolean(key) && output !== undefined && (output.unread === true || output.running === true);
  const retries = useRef({ key: "", count: 0 });
  // Started over for a new read, through useKept (keptValue.ts): a ref read during render keeps this
  // hook out of the React Compiler.
  useKept(retries, (last) => (last.key !== key ? { key, count: 0 } : last));
  useEffect(() => {
    if (!wanted) return;
    const isPrefetch = missing;
    if (!isPrefetch && (!unsettled || retries.current.count >= BACKGROUND_REREAD_LIMIT)) return;
    const delay = isPrefetch ? BACKGROUND_PREFETCH_DELAY_MS : BACKGROUND_REREAD_MS * 2 ** retries.current.count;
    const start = Date.now();
    const dueAt = start + delay;
    let timer: ReturnType<typeof setTimeout> | undefined;
    let done = false;
    let unsubscribe = () => {};
    const clear = () => {
      if (timer !== undefined) {
        clearTimeout(timer);
        timer = undefined;
      }
    };
    const fire = () => {
      if (done) return;
      done = true;
      clear();
      unsubscribe();
      if (!isPrefetch) retries.current.count += 1;
      void request();
    };
    const arm = (now: number) => {
      if (done || timer !== undefined) return;
      const left = dueAt - now;
      if (left <= 0) {
        fire();
        return;
      }
      // timeout: prefetch or reread unsettled background task output; hibernates while hidden.
      timer = setTimeout(() => {
        timer = undefined;
        fire();
      }, left);
    };
    if (!isPageHidden()) arm(start);
    if (!done) {
      unsubscribe = onPageVisibilityChange((hidden) => {
        if (done) return;
        if (hidden) clear();
        else arm(Date.now());
      });
    }
    return () => {
      done = true;
      clear();
      unsubscribe();
    };
  }, [wanted, missing, unsettled, output, request]);
  // A read that failed, or found the process still running (the harness said it ended before the
  // registry wrote its exit), is not final: a click reads again rather than opening what it has.
  return {
    output: output ?? {},
    settled: !key || (output !== undefined && !output.running && !output.unread),
    request,
  };
}

/// A tray row's live tail. The caller's `open` is the stop predicate: the effect also stops its
/// clock and ignores late replies when the row closes or unmounts; a hidden page reads nothing.
export function useLiveBackgroundTaskOutput(
  toolCallId: string | undefined,
  processId: string | undefined,
  open: boolean,
): BackgroundTaskOutput {
  const reader = useContext(BackgroundTaskOutputContext);
  const [read, setRead] = useState<{ key: string; output: BackgroundTaskOutput }>();
  const key = reader ? `${reader.sessionId}\u0000${toolCallId ?? ""}\u0000${processId ?? ""}` : "";
  useEffect(() => {
    if (!reader || !open || (!toolCallId && !processId)) return;
    let current = true;
    let reading = false;
    const read = () => {
      if (reading) return;
      reading = true;
      readBackgroundTaskOutput(reader, toolCallId, processId).then(
        (output) => {
          reading = false;
          if (current) setRead({ key, output });
        },
        () => {
          reading = false;
          if (current) setRead({ key, output: {} });
        },
      );
    };
    read();
    // The page clock owns the repeat: no timer while the page is hidden, and the next read comes a
    // full interval after it shows. The row's close or unmount stops it.
    const stop = visibleInterval("background-task-tail", read, 1200);
    return () => {
      current = false;
      stop();
    };
  }, [reader, open, toolCallId, processId, key]);
  return read?.key === key ? read.output : {};
}
