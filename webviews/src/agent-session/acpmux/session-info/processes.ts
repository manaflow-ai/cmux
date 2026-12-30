// The chat's background processes from acpmux's registry (cmux-tui/crates/acpmux/docs/
// background-processes.md): `_acpmux/process/list {sessionId}` when Session Info shows, then each
// `_acpmux/process_update`. One record per background command, for every harness (Claude Code shells,
// Codex terminals). A dev server is told apart by its command or by `preview` (an address its own
// output printed that accepted a loopback connect, hub/processes.rs); cmux-next never scans processes or ports.
//
// The transcript knows commands too: Claude's background Bash calls, including Ctrl-B ones
// (conversation/runInBackground.ts), and their `background_task_update` ends
// (summary/sessionSummary.ts). `backgroundCommands` merges both into the one list that Session Info,
// the summary card, the running turn's line and the tray (subagents/runningTray.ts) read.
// The registry wins: a transcript task whose call started a listed process is that process.
import { acpmuxSend } from "../conversation/acpmuxSends";
import type { Translate } from "../i18n";
import { useCallback, useEffect, useLayoutEffect, useRef, useState } from "react";
import type { SummaryBackgroundTask } from "../summary/sessionSummary";
import { replayProcessUpdates } from "./processUpdateReplay";
import { commandWorkLabel } from "./commandWorkLabel";

export type SessionInfoProcess = {
  /// acpmux's id, `<sessionId>/<task id>`: what `_acpmux/process/kill` takes.
  id: string;
  /// The Bash or exec call that started it: the transcript task of the same id is this process
  /// (`backgroundCommands`); its terminal opens by it (processTerminal.ts).
  toolCallId?: string;
  command: string;
  /// What the starting call says it does (Claude's Bash `description`), kept by acpmux so a client
  /// that never loaded the call can name it. None from Codex.
  description?: string;
  /// The subagent whose call started it (acpmux's `subagentSessionId`).
  subagent?: string;
  /// The workflow agent (Claude's agent id, acpmux's `workflowAgentId`) whose call started it;
  /// Session Info lists it under that agent (summary/workflowView.ts `attributeCommands`).
  workflowAgent?: string;
  /// Unix ms.
  startedAt: number;
  endedAt?: number;
  /// `running`, `exited`, `failed`, `killed` or `lost`.
  state: string;
  /// The page it serves: a loopback address its own output printed that accepted a connect
  /// (hub/processes.rs). Only while it runs.
  preview?: ProcessPreview;
  /// `false`: `_acpmux/process/kill` cannot stop it (an ACP agent's command, hub/acp_background.rs).
  stoppable?: false;
};

/// A dev server's page: `http://localhost:5173/` and its port.
export type ProcessPreview = { url: string; port: number };

/// `value` as a page this Mac's preview opens (loopback http, URL+AgentPanePreview.swift), else undefined.
function previewOf(value: unknown): ProcessPreview | undefined {
  const raw = (value ?? {}) as Record<string, unknown>;
  const port = raw.port;
  if (typeof raw.url !== "string" || typeof port !== "number" || !Number.isInteger(port) || port < 1 || port > 65_535)
    return undefined;
  try {
    const url = new URL(raw.url);
    if (url.protocol !== "http:" && url.protocol !== "https:") return undefined;
    if (url.hostname !== "localhost" && url.hostname !== "127.0.0.1") return undefined;
    return { url: url.href, port };
  } catch {
    return undefined;
  }
}

/// One wire record for chat `sessionId`; undefined for another chat's or a malformed one.
function processOf(value: unknown, sessionId: string): SessionInfoProcess | undefined {
  const raw = (value ?? {}) as Record<string, unknown>;
  if (typeof raw.id !== "string" || raw.sessionId !== sessionId) return undefined;
  if (typeof raw.command !== "string" || typeof raw.state !== "string" || typeof raw.startedAt !== "number")
    return undefined;
  const preview = raw.state === "running" ? previewOf(raw.preview) : undefined;
  return {
    id: raw.id,
    ...(typeof raw.toolCallId === "string" && raw.toolCallId ? { toolCallId: raw.toolCallId } : {}),
    command: raw.command,
    ...(typeof raw.description === "string" && raw.description.trim() ? { description: raw.description.trim() } : {}),
    ...(typeof raw.subagentSessionId === "string" && raw.subagentSessionId ? { subagent: raw.subagentSessionId } : {}),
    ...(typeof raw.workflowAgentId === "string" && raw.workflowAgentId ? { workflowAgent: raw.workflowAgentId } : {}),
    startedAt: raw.startedAt,
    ...(typeof raw.endedAt === "number" ? { endedAt: raw.endedAt } : {}),
    state: raw.state,
    ...(preview ? { preview } : {}),
    ...(raw.stoppable === false ? { stoppable: false as const } : {}),
  };
}

/// The chat's processes from a `process/list` reply, in start order.
export function processesOf(reply: unknown, sessionId: string): SessionInfoProcess[] {
  const list = (reply as { processes?: unknown } | undefined)?.processes;
  if (!Array.isArray(list) || list.length === 0) return [];
  const out: SessionInfoProcess[] = [];
  for (let i = 0; i < list.length; i += 1) {
    const process = processOf(list[i], sessionId);
    if (process) out.push(process);
  }
  return out;
}

/// `processes` with the update's record replacing its old one or added last; the same array
/// for another chat's record.
export function mergeProcess(
  processes: readonly SessionInfoProcess[],
  value: unknown,
  sessionId: string,
): readonly SessionInfoProcess[] {
  const process = processOf(value, sessionId);
  if (!process) return processes;
  let index = -1;
  for (let i = 0; i < processes.length; i += 1) {
    if (processes[i]!.id === process.id) {
      index = i;
      break;
    }
  }
  if (index < 0) return [...processes, process];
  const next = processes.slice();
  next[index] = process;
  return next;
}

/// What the pane's acpmux client offers for them.
export type ProcessSource = {
  /// With `recent`: running ones, the `recent` that ended last and those ended within `endedWithin` ms;
  /// the reply says `recent`, `omitted`, `endedBefore` (direct.ts `listProcesses`). Without `recent`, the whole list.
  listProcesses(sessionId: string, recent?: number, endedWithin?: number): Promise<unknown>;
  /// The processes the tool calls `calls` started, however old (direct.ts `listProcessCalls`).
  /// Absent or failing, the registry holds the whole list.
  listProcessCalls?(sessionId: string, calls: readonly string[]): Promise<readonly unknown[]>;
  /// Registers the `process_update` listener; returns its removal.
  listFinishedPage?(sessionId: string, limit: number, cursor?: string): Promise<unknown>;
  watchProcesses(listener: (process: unknown) => void): () => void;
};

/// The registry's view of a chat: its processes, and whether a `process/list` answered (else only
/// updates since subscription are known). `omitted`: ended processes not held and started by no
/// call of the window's `calls` (`RegistryWindow`); whole-history count is held plus `omitted`
/// (`backgroundRowCount`). None while the whole list is held.
export type ProcessRegistry = {
  processes: readonly SessionInfoProcess[];
  listed: boolean;
  omitted?: number; /// True while additional older finished processes remain on the daemon.
  hasMoreFinished?: boolean;
  /// True while a finished-process page fetch is in flight.
  loadingMoreFinished?: boolean;
  /// Fetch the next newest-first page of finished processes on demand.
  loadMoreFinished?: () => void;
};

const NO_PROCESSES: ProcessRegistry = { processes: [], listed: false };

/// Ended processes held beside every running one while no whole-history list shows (direct.ts
/// `listProcesses` `recent`, `useProcessRegistry`). Session Info, the summary card's tasks and the
/// Background tasks panel read the whole history while open.
export const PROCESS_LIST_RECENT = 500;

/// What the registry holds without a whole-history list: every running process, the
/// `PROCESS_LIST_RECENT` that ended last, those ended within `endedWithin` ms (the tray's linger,
/// App.tsx), and those started by `calls` (transcript tasks, a subagent view), re-read as `calls` grows.
/// Anything once held stays held, so nothing in the tray disappears; `omitted` counts the rest.
export type RegistryWindow = { readonly calls: readonly string[]; readonly endedWithin: number };

type RegistryState = ProcessRegistry & {
  sessionId?: string;
  /// Held under a window: `omitted` and `endedBefore` are the reply's, kept current.
  partial?: boolean;
  /// acpmux's split (`endedBefore`): every ended process not held ended before it.
  endedBefore?: number;
};

/// `record` was left out of the recent reply: it ended before the split (a process ends once, so
/// a new one ends after it).
const leftOut = (record: SessionInfoProcess, endedBefore: number | undefined) =>
  endedBefore !== undefined && record.state !== "running" && (record.endedAt ?? 0) < endedBefore;

const processIndexCache = new WeakMap<readonly SessionInfoProcess[], Map<string, number>>();

function cachedProcessIndex(processes: readonly SessionInfoProcess[]): Map<string, number> {
  let index = processIndexCache.get(processes);
  if (!index) {
    index = new Map<string, number>();
    for (let j = 0; j < processes.length; j += 1) index.set(processes[j]!.id, j);
    processIndexCache.set(processes, index);
  }
  return index;
}

/// `records` arrived for chat `state` (updates or a calls read): each replaces its old record or is
/// added last; one the recent reply left out leaves `omitted`. Same state if nothing changed.
export function arriveProcesses(state: RegistryState, records: readonly SessionInfoProcess[]): RegistryState {
  if (records.length === 0) return state;
  const base = state.processes;
  let next: SessionInfoProcess[] | undefined;
  let omitted = state.omitted ?? 0;
  let baseIndex = processIndexCache.get(base);
  const useIndex = baseIndex !== undefined || records.length > 4;
  let addedIndex: Map<string, number> | undefined;
  if (useIndex && !baseIndex) baseIndex = cachedProcessIndex(base);

  for (let i = 0; i < records.length; i += 1) {
    const record = records[i]!;
    let at: number | undefined;
    if (baseIndex) {
      at = addedIndex?.get(record.id) ?? baseIndex.get(record.id);
    } else {
      const list = next ?? base;
      for (let j = list.length - 1; j >= 0; j -= 1) {
        if (list[j]!.id === record.id) {
          at = j;
          break;
        }
      }
    }
    if (at !== undefined) {
      const current = next ? next[at] : base[at];
      if (current === record) continue;
      next ??= base.slice();
      next[at] = record;
      continue;
    }
    if (state.partial && leftOut(record, state.endedBefore)) omitted = Math.max(0, omitted - 1);
    next ??= base.slice();
    if (baseIndex) {
      addedIndex ??= new Map<string, number>();
      addedIndex.set(record.id, next.length);
    }
    next.push(record);
  }
  if (!next) return state;
  return { ...state, processes: next, ...(state.partial ? { omitted } : {}) };
}

/// The state a recent reply makes: its records, then updates since it was asked (`pending`, newer),
/// then what the chat held (`held`) and read by calls (`called`), each once. `omitted` is the
/// reply's less every held record it left out.
export function recentState(
  sessionId: string,
  reply: { processes?: unknown; omitted?: unknown; endedBefore?: unknown },
  pending: ReadonlyMap<string, SessionInfoProcess>,
  held: readonly SessionInfoProcess[],
  called: readonly SessionInfoProcess[],
): RegistryState {
  const listed = processesOf(reply, sessionId);
  const replied = new Set<string>();
  for (let i = 0; i < listed.length; i += 1) replied.add(listed[i]!.id);
  const replayed = replayProcessUpdates(listed, pending);
  const processes = replayed === listed ? listed.slice() : (replayed as SessionInfoProcess[]);
  const have = new Set<string>();
  for (let i = 0; i < processes.length; i += 1) have.add(processes[i]!.id);
  for (let i = 0; i < held.length; i += 1) {
    const record = held[i]!;
    if (!have.has(record.id)) {
      have.add(record.id);
      processes.push(record);
    }
  }
  for (let i = 0; i < called.length; i += 1) {
    const record = called[i]!;
    if (!have.has(record.id)) {
      have.add(record.id);
      processes.push(record);
    }
  }
  const endedBefore = typeof reply.endedBefore === "number" ? reply.endedBefore : undefined;
  let omitted = typeof reply.omitted === "number" ? reply.omitted : 0;
  for (let i = 0; i < processes.length; i += 1) {
    const process = processes[i]!;
    if (!replied.has(process.id) && leftOut(process, endedBefore)) omitted -= 1;
  }
  return {
    sessionId,
    processes,
    listed: true,
    partial: true,
    omitted: Math.max(0, omitted),
    ...(endedBefore === undefined ? {} : { endedBefore }),
  };
}

/// What a page holds of `processes` without a whole-history list: every running one and the newest
/// `recent` ended, in order (acpmux hub/processes.rs `recent_snapshot`). The same array if nothing
/// more is held, so updates to a short list copy nothing extra.
export function recentProcesses(
  processes: readonly SessionInfoProcess[],
  recent: number = PROCESS_LIST_RECENT,
): readonly SessionInfoProcess[] {
  let ended = 0;
  for (const process of processes) if (process.state !== "running") ended += 1;
  if (ended <= recent) return processes;
  let drop = ended - recent;
  return processes.filter((process) => process.state === "running" || drop-- <= 0);
}

/// `state` cut to a window, re-read from nothing (the whole-history list closed on an idle chat, so
/// no recent read follows): running, in `keep` (seen running here), started by `calls`, ended within
/// `endedWithin` ms of `now`, and the `PROCESS_LIST_RECENT` that ended last (by end, then start).
/// `omitted` counts the rest, `endedBefore` is the splitting end, as a recent reply would. Same state
/// when it holds no whole list.
function windowState(
  state: RegistryState,
  keep: ReadonlySet<string>,
  calls: readonly string[],
  endedWithin: number,
  now: number,
): RegistryState {
  if (!state.listed || state.partial) return state;
  const procs = state.processes;
  const called = calls.length > 0 ? new Set(calls) : undefined;
  const cutoff = now - endedWithin;
  const endedAtList: number[] = [];
  const endedPosList: number[] = [];
  for (let at = 0; at < procs.length; at += 1) {
    const process = procs[at]!;
    if (
      process.state === "running" ||
      keep.has(process.id) ||
      (called !== undefined && process.toolCallId !== undefined && called.has(process.toolCallId)) ||
      (process.endedAt ?? 0) >= cutoff
    ) {
      continue;
    }
    endedAtList.push(process.endedAt ?? 0);
    endedPosList.push(at);
  }
  const endedLen = endedPosList.length;
  const dropCount = endedLen - PROCESS_LIST_RECENT;
  if (dropCount <= 0) return { ...state, partial: true, omitted: 0 };

  // Min-heap of size PROCESS_LIST_RECENT keeping the newest ended processes by (endedAt, at).
  const k = PROCESS_LIST_RECENT;
  const heap = new Int32Array(k);
  const less = (a: number, b: number) => {
    const ea = endedAtList[a]!;
    const eb = endedAtList[b]!;
    return ea !== eb ? ea < eb : endedPosList[a]! < endedPosList[b]!;
  };
  for (let i = 0; i < k; i += 1) heap[i] = i;
  for (let start = (k >> 1) - 1; start >= 0; start -= 1) {
    let idx = start;
    const item = heap[idx]!;
    while (true) {
      const left = (idx << 1) + 1;
      if (left >= k) break;
      const right = left + 1;
      const smallest = right < k && less(heap[right]!, heap[left]!) ? right : left;
      if (!less(heap[smallest]!, item)) break;
      heap[idx] = heap[smallest]!;
      idx = smallest;
    }
    heap[idx] = item;
  }
  const gone = new Set<string>();
  for (let i = k; i < endedLen; i += 1) {
    const top = heap[0]!;
    if (less(top, i)) {
      gone.add(procs[endedPosList[top]!]!.id);
      let idx = 0;
      while (true) {
        const left = (idx << 1) + 1;
        if (left >= k) break;
        const right = left + 1;
        const smallest = right < k && less(heap[right]!, heap[left]!) ? right : left;
        if (!less(heap[smallest]!, i)) break;
        heap[idx] = heap[smallest]!;
        idx = smallest;
      }
      heap[idx] = i;
    } else {
      gone.add(procs[endedPosList[i]!]!.id);
    }
  }
  const endedBefore = endedAtList[heap[0]!] || undefined;
  const kept: SessionInfoProcess[] = [];
  for (let i = 0; i < procs.length; i += 1) {
    const process = procs[i]!;
    if (!gone.has(process.id)) kept.push(process);
  }
  return {
    ...state,
    processes: kept,
    partial: true,
    omitted: dropCount,
    ...(endedBefore === undefined ? {} : { endedBefore }),
  };
}

/// Chat `sessionId`'s background processes while `live` or while a known one still runs (so its end
/// arrives), kept current from updates. A failed listing leaves what updates said. Going quiet keeps
/// the last records until the next listing, so a count doesn't drop to zero and back.
///
/// `window`: no whole-history list shows, so only what it names is read and held (`RegistryWindow`),
/// keeping a god chat's history in acpmux, not the page heap. Without it (Session Info, summary
/// card tasks, Background tasks panel), everything is read. The page shows the same either way: tray
/// and running line read the window, counts add `omitted`. An acpmux or host that cannot read a
/// window is read whole.
export function useProcessRegistry(
  source: ProcessSource | undefined,
  sessionId: string | undefined,
  live: boolean,
  window?: RegistryWindow,
): ProcessRegistry {
  const [state, setState] = useState<RegistryState>(NO_PROCESSES);
  // A source that could not read a window for this chat: read whole from then on.
  const [refused, setRefused] = useState<string>();
  const windowed = window !== undefined && source?.listProcessCalls !== undefined && refused !== sessionId;
  const running = state.sessionId === sessionId && state.processes.some((process) => process.state === "running");
  // The chat whose registry was read once since it opened. A quiet chat is read once on open, so a
  // command still running from an earlier turn is in the composer hat before the next send, not
  // brought in a beat after the composer cleared (Leo, 2026-11-24:
  // "composer hat seems to be getting a lot of flickers recently. it needs to stay tight like the
  // composer"). If nothing runs, the read ends: a quiet chat holds no subscription.
  const [openRead, setOpenRead] = useState<string>();
  const on = live || running || (sessionId !== undefined && openRead !== sessionId);
  // The window's calls as of now, for a read in flight; and the calls read so far.
  const calls = useRef<readonly string[]>([]);
  const windowCalls = window?.calls;
  const endedWithin = window?.endedWithin;
  const endedWithinRef = useRef<number | undefined>(undefined);
  const asked = useRef<{ sessionId?: string; calls: Set<string> }>({ calls: new Set() });
  // Processes this view saw run: the tray may show one as just ended, so a window read after the
  // whole list keeps it (`recentState` `held`).
  const seenRunning = useRef<{ sessionId?: string; ids: Set<string>; read?: readonly SessionInfoProcess[] }>({
    ids: new Set(),
  });
  // Refs are written here, never in render; only effects and reads in flight read them.
  // Declared before the effects that read them, so it runs first on every commit.
  useEffect(() => {
    calls.current = windowCalls ?? [];
    endedWithinRef.current = endedWithin;
    if (asked.current.sessionId !== sessionId || !windowed) asked.current = { sessionId, calls: new Set() };
    if (seenRunning.current.sessionId !== sessionId) seenRunning.current = { sessionId, ids: new Set() };
    // Read once per new list, not per render.
    if (state.sessionId === sessionId && seenRunning.current.read !== state.processes) {
      seenRunning.current.read = state.processes;
      for (const process of state.processes) if (process.state === "running") seenRunning.current.ids.add(process.id);
    }
  }, [windowCalls, endedWithin, sessionId, windowed, state]);
  useEffect(() => {
    // Closing the history releases older rows even when an idle chat needs no subscription; every
    // process the window's calls started is held, so they need no read.
    if (windowed && sessionId) {
      setState((known) => {
        if (known.sessionId !== sessionId) return known;
        const within = endedWithinRef.current ?? 0;
        const cut = windowState(known, seenRunning.current.ids, calls.current, within, Date.now());
        if (cut !== known) for (const call of calls.current) asked.current.calls.add(call);
        return cut;
      });
    }
    if (!source || !sessionId || !on) return;
    let current = true;
    // This subscription's updates, newer than the list's records.
    // Keep only the latest per process ID while the list is pending.
    const pending = new Map<string, SessionInfoProcess>();
    let awaitingList = true;
    // Another chat's records are not reset here: the return reads them as none, and a reset
    // rendered the pane twice before a chat switch's first frame painted.
    const stop = source.watchProcesses((value) => {
      const process = processOf(value, sessionId);
      if (!process) return;
      if (awaitingList) pending.set(process.id, process);
      setState((known) =>
        known.sessionId === sessionId
          ? arriveProcesses(known, [process])
          : { sessionId, processes: [process], listed: false },
      );
    });
    const settle = () => {
      awaitingList = false;
      pending.clear();
      if (current) setOpenRead(sessionId);
    };
    const whole = (reply: unknown) => {
      const listed = processesOf(reply, sessionId);
      // Buffered updates win over the stale list snapshot.
      const reconciled = replayProcessUpdates(listed, pending);
      settle();
      setState({
        sessionId,
        processes: reconciled,
        // A reply without its list (a daemon that keeps none) lists nothing.
        listed: Array.isArray((reply as { processes?: unknown } | undefined)?.processes),
      });
    };
    if (!windowed) {
      void source.listProcesses(sessionId).then((reply) => current && whole(reply), settle);
    } else {
      const readCalls = source.listProcessCalls?.bind(source);
      const read = async () => {
        let reply: { processes?: unknown; recent?: unknown; omitted?: unknown; endedBefore?: unknown } | undefined;
        try {
          reply = (await source.listProcesses(sessionId, PROCESS_LIST_RECENT, endedWithinRef.current)) as typeof reply;
        } catch {
          return settle();
        }
        if (!current) return;
        // Read whole: an acpmux without `recent` answered its whole list.
        if (reply?.recent !== PROCESS_LIST_RECENT || !readCalls) return whole(reply);
        // Read the transcript's calls before showing the list, so a shell it names never shows first as
        // the transcript's and then as the registry's. Skip when nothing was omitted or the call is
        // already present in the recent reply (avoids redundant `_acpmux/process/list {calls}` RPCs).
        const called: SessionInfoProcess[] = [];
        const replyOmitted = typeof reply?.omitted === "number" ? reply.omitted : 0;
        if (replyOmitted > 0) {
          const replyCallIds = new Set<string>();
          for (const process of processesOf(reply, sessionId)) {
            if (process.toolCallId) replyCallIds.add(process.toolCallId);
          }
          for (let round = 0; round < 8; round += 1) {
            const unasked: string[] = [];
            for (const call of calls.current) {
              if (asked.current.calls.has(call)) continue;
              if (replyCallIds.has(call)) {
                asked.current.calls.add(call);
                continue;
              }
              unasked.push(call);
            }
            if (unasked.length === 0) break;
            let records: readonly unknown[];
            try {
              records = await readCalls(sessionId, unasked);
            } catch {
              // A host or acpmux that cannot read `calls`: whole list from now on.
              if (current) setRefused(sessionId);
              return;
            }
            if (!current) return;
            for (const call of unasked) asked.current.calls.add(call);
            for (const value of records) {
              const process = processOf(value, sessionId);
              if (process) called.push(process);
            }
          }
        } else {
          for (const call of calls.current) asked.current.calls.add(call);
        }
        const recent = reply;
        setState((known) => {
          const mine = known.sessionId === sessionId ? known : undefined;
          // After the whole list: only what this view saw run stays beside the window.
          const held = mine?.partial
            ? mine.processes
            : (mine?.processes.filter((process) => seenRunning.current.ids.has(process.id)) ?? []);
          return recentState(sessionId, recent, pending, held, called);
        });
        settle();
      };
      void read();
    }
    return () => {
      current = false;
      settle();
      stop();
    };
    // `calls` and `endedWithin` are refs, read when the list is: a new call is read below.
  }, [source, sessionId, on, windowed]);
  // Transcript calls not yet read (older rows, an opened subagent view): their processes join
  // what the registry holds.
  const partial = windowed && state.sessionId === sessionId && state.partial === true;
  const shownCalls = window?.calls;
  const omittedCount = state.sessionId === sessionId ? (state.omitted ?? 0) : 0;
  const heldToolCalls = useRef<{ sessionId?: string; list?: readonly SessionInfoProcess[]; ids: Set<string> }>({
    ids: new Set(),
  });
  useEffect(() => {
    if (!partial || !source?.listProcessCalls || !sessionId || !shownCalls) return;
    // When nothing was omitted by the daemon, every process is already held (and new ones arrive
    // over `watchProcesses`), so querying `calls` cannot discover anything missing.
    if (omittedCount <= 0) {
      for (const call of shownCalls) asked.current.calls.add(call);
      return;
    }
    if (heldToolCalls.current.sessionId !== sessionId || heldToolCalls.current.list !== state.processes) {
      const ids = new Set<string>();
      for (const process of state.processes) {
        if (process.toolCallId) ids.add(process.toolCallId);
      }
      heldToolCalls.current = { sessionId, list: state.processes, ids };
    }
    const unasked: string[] = [];
    for (const call of shownCalls) {
      if (asked.current.calls.has(call)) continue;
      if (heldToolCalls.current.ids.has(call)) {
        asked.current.calls.add(call);
        continue;
      }
      unasked.push(call);
    }
    if (unasked.length === 0) return;
    const book = asked.current;
    for (const call of unasked) book.calls.add(call);
    source.listProcessCalls(sessionId, unasked).then(
      (records) => {
        const arrived: SessionInfoProcess[] = [];
        for (let i = 0; i < records.length; i += 1) {
          const process = processOf(records[i], sessionId);
          if (process) arrived.push(process);
        }
        setState((known) => (known.sessionId === sessionId ? arriveProcesses(known, arrived) : known));
      },
      () => {
        for (const call of unasked) book.calls.delete(call);
        setRefused(sessionId);
      },
    );
  }, [partial, source, sessionId, shownCalls, omittedCount, state.processes]);
  // Progressive newest-first finished-process paging when `omitted > 0`: never drains tens of
  // thousands of finished commands up front; fetches one lightweight page on demand as the user
  // scrolls near the end of the loaded finished list.
  const finishedCursorRef = useRef<{ sessionId?: string; cursor?: string; exhausted: boolean; inflight: boolean }>({
    sessionId,
    exhausted: false,
    inflight: false,
  });
  const [exhaustedSession, setExhaustedSession] = useState<string | undefined>(undefined);
  if (exhaustedSession !== undefined && exhaustedSession !== sessionId) setExhaustedSession(undefined);
  const [loadingMoreFinished, setLoadingMoreFinished] = useState(false);
  useLayoutEffect(() => {
    if (finishedCursorRef.current.sessionId !== sessionId) {
      finishedCursorRef.current = { sessionId, cursor: undefined, exhausted: false, inflight: false };
    }
  }, [sessionId]);
  const hasMoreFinished =
    state.sessionId === sessionId &&
    (state.omitted ?? 0) > 0 &&
    exhaustedSession !== sessionId &&
    source?.listFinishedPage !== undefined;
  const loadMoreFinished = useCallback(() => {
    if (!source?.listFinishedPage || !sessionId) return;
    const book = finishedCursorRef.current;
    if (book.sessionId !== sessionId || book.inflight || book.exhausted) return;
    // Start paging from the oldest finished process already held in `state` when no cursor is set.
    let cursor = book.cursor;
    if (!cursor && state.sessionId === sessionId) {
      let oldest: SessionInfoProcess | undefined;
      for (const proc of state.processes) {
        if (proc.state === "running") continue;
        if (!oldest || (proc.endedAt ?? proc.startedAt) < (oldest.endedAt ?? oldest.startedAt)) oldest = proc;
      }
      cursor = oldest?.id;
    }
    book.inflight = true;
    setLoadingMoreFinished(true);
    void source
      .listFinishedPage(sessionId, 100, cursor)
      .then((raw) => {
        if (finishedCursorRef.current.sessionId !== sessionId) return;
        const reply = (raw ?? {}) as {
          processes?: unknown;
          nextCursor?: unknown;
          hasMore?: unknown;
          totalFinished?: unknown;
        };
        const page = processesOf(reply, sessionId);
        const nextCursor =
          typeof reply.nextCursor === "string" && reply.nextCursor.length > 0 ? reply.nextCursor : undefined;
        const more = reply.hasMore === true || nextCursor !== undefined;
        finishedCursorRef.current.cursor = nextCursor ?? page.at(-1)?.id ?? cursor;
        const exhausted = !more || page.length === 0;
        finishedCursorRef.current.exhausted = exhausted;
        if (exhausted) setExhaustedSession(sessionId);
        if (page.length > 0) {
          setState((known) => {
            if (known.sessionId !== sessionId) return known;
            const merged = arriveProcesses(known, page);
            let loadedFinished = 0;
            for (let i = 0; i < merged.processes.length; i += 1) {
              if (merged.processes[i]!.state !== "running") loadedFinished += 1;
            }
            const nextOmitted =
              typeof reply.totalFinished === "number"
                ? Math.max(0, reply.totalFinished - loadedFinished)
                : Math.max(0, (known.omitted ?? 0) - (merged.processes.length - known.processes.length));
            return { ...merged, omitted: nextOmitted };
          });
        } else if (!more) {
          setState((known) => (known.sessionId === sessionId ? { ...known, omitted: 0 } : known));
        }
      })
      .catch(() => {
        // Leave state intact so scrolling can retry cleanly later.
      })
      .finally(() => {
        if (finishedCursorRef.current.sessionId === sessionId) {
          finishedCursorRef.current.inflight = false;
          setLoadingMoreFinished(false);
        }
      });
  }, [source, sessionId, state.sessionId, state.processes]);

  if (state.sessionId !== sessionId) return NO_PROCESSES;
  return {
    ...state,
    hasMoreFinished,
    loadingMoreFinished,
    ...(hasMoreFinished ? { loadMoreFinished } : {}),
  };
}

/// Rows Session Info's Background tasks lists for these processes and transcript tasks
/// (`sessionInfoLists`), plus `omitted` processes the registry doesn't hold
/// (`ProcessRegistry.omitted`): each ended, started by no transcript call, one row each.
/// The whole history's count, whatever the registry holds.
export function backgroundRowCount(
  processes: readonly SessionInfoProcess[],
  transcript: readonly SummaryBackgroundTask[],
  listed: boolean,
  omitted = 0,
): number {
  const { servers, tasks } = sessionInfoLists(processes, transcript, listed);
  return servers.length + tasks.length + omitted;
}

/// Chat `sessionId`'s background processes while `live` (Session Info shows), kept current from
/// updates. A failed listing leaves what updates said.
export function useSessionInfoProcesses(
  source: ProcessSource | undefined,
  sessionId: string | undefined,
  live: boolean,
): readonly SessionInfoProcess[] {
  return useProcessRegistry(source, sessionId, live).processes;
}

/// One background command, from the registry or only the transcript.
export type BackgroundCommand = {
  /// The registry's process id, else the transcript's tool call id.
  id: string;
  command: string;
  /// What the starting call says it does (Claude's Bash `description`); the tray names it by this
  /// (`commandLabel`).
  description?: string;
  /// The subagent whose call started it, from the registry: the tray names it on the line.
  subagent?: string;
  /// The workflow agent whose call started it, from the registry (Claude's agent id).
  workflowAgent?: string;
  /// `lost`: acpmux lost track of a registry process (daemon restarted); the transcript never says so.
  state: SummaryBackgroundTask["state"] | "lost";
  /// The call that started it: its terminal opens by it (processTerminal.ts).
  toolCallId?: string;
  /// The registry's id, which Stop (`_acpmux/process/kill`) takes; none for transcript-only.
  processId?: string;
  /// `false`: the registry lists it, but nothing can stop it on its own (an ACP agent's command):
  /// no Stop (`stopId`).
  stoppable?: false;
  /// Epoch ms, for its elapsed time.
  startedAt?: number;
  endedAt?: number;
  /// The page it serves, from the registry (`SessionInfoProcess.preview`).
  preview?: ProcessPreview;
};

/// The id a command's Stop sends (`_acpmux/process/kill`): its registry id, unless acpmux says it
/// cannot stop it. Undefined: no Stop.
export const stopId = (command: BackgroundCommand): string | undefined =>
  command.stoppable === false ? undefined : command.processId;

/// The key a command enters its list under (ui/presence.ts `useArrivals`): the starting call, which
/// stays when the registry lists a command only the transcript knew.
export const arrivalKey = (command: BackgroundCommand) => command.toolCallId ?? command.id;

/// A registry state as a command's: `exited` finished, `killed` stopped.
const PROCESS_STATE: Record<string, BackgroundCommand["state"]> = {
  running: "running",
  exited: "completed",
  failed: "failed",
  killed: "stopped",
  lost: "lost",
};

/// How long a transcript task may say running with no registry list to confirm it. Its end row is
/// lost when the harness that ran it exits (a restart, a host reboot, a resumed chat), and a chat
/// whose registry never answers (a hung or older acpmux, a peer's chat) has nothing else to end it:
/// the bar said "4 background commands running" with clocks at 26h to 114h (c-0b6dbbc429). A
/// command the registry lists keeps its own clock, however long it runs.
export const UNCONFIRMED_RUNNING_MS = 12 * 60 * 60 * 1000;

/// The chat's background commands: registry processes, then transcript tasks no process stands for.
/// Once the registry has listed (`listed`) it knows every running command, so an unknown transcript
/// task still saying running (pre-registry, or ended unseen) is dropped rather than shown running forever.
/// Before it lists, one that started more than `UNCONFIRMED_RUNNING_MS` ago is stopped, not running.
export function backgroundCommands(
  processes: readonly SessionInfoProcess[],
  transcript: readonly SummaryBackgroundTask[],
  listed: boolean,
  now: number = Date.now(),
): BackgroundCommand[] {
  let described: Map<string, string> | undefined;
  for (let i = 0; i < transcript.length; i += 1) {
    const task = transcript[i]!;
    if (task.description) {
      described ??= new Map();
      described.set(task.id, task.description);
    }
  }
  const out: BackgroundCommand[] = [];
  let known: Set<string> | undefined;
  for (let i = 0; i < processes.length; i += 1) {
    const process = processes[i]!;
    const toolCallId = process.toolCallId;
    if (toolCallId) {
      known ??= new Set();
      known.add(toolCallId);
    }
    const transcriptDesc = toolCallId && described ? described.get(toolCallId) : undefined;
    const description = transcriptDesc ?? (process.description || undefined);
    out.push({
      id: process.id,
      command: process.command,
      ...(description !== undefined ? { description } : {}),
      ...(process.subagent ? { subagent: process.subagent } : {}),
      ...(process.workflowAgent ? { workflowAgent: process.workflowAgent } : {}),
      state: PROCESS_STATE[process.state] ?? "stopped",
      processId: process.id,
      startedAt: process.startedAt,
      ...(toolCallId ? { toolCallId } : {}),
      ...(process.endedAt !== undefined ? { endedAt: process.endedAt } : {}),
      ...(process.preview ? { preview: process.preview } : {}),
      ...(process.stoppable === false ? { stoppable: false as const } : {}),
    });
  }
  for (let i = 0; i < transcript.length; i += 1) {
    const task = transcript[i]!;
    if ((known && known.has(task.id)) || (listed && task.state === "running")) continue;
    out.push({
      id: task.id,
      command: task.command,
      ...(task.description ? { description: task.description } : {}),
      state:
        task.state === "running" && task.startedAt !== undefined && now - task.startedAt > UNCONFIRMED_RUNNING_MS
          ? "stopped"
          : task.state,
      toolCallId: task.id,
      ...(task.startedAt !== undefined ? { startedAt: task.startedAt } : {}),
    });
  }
  return out;
}

/// A command's leading shell words, each with its end, and where the first part ends at `&&` or `;`.
/// One pass, quotes kept whole: no backtracking pattern.
function leadingWords(text: string, from: number): { words: { word: string; end: number }[]; end: number } {
  const words: { word: string; end: number }[] = [];
  let index = from;
  for (;;) {
    while (index < text.length && /\s/.test(text[index]!)) index += 1;
    if (index >= text.length) return { words, end: -1 };
    if (text.startsWith("&&", index)) return { words, end: index + 2 };
    if (text[index] === ";") return { words, end: index + 1 };
    if (text[index] === "|" || text[index] === "&") return { words, end: -1 };
    let word = "";
    while (index < text.length && !/[\s;&|]/.test(text[index]!)) {
      const quote = text[index]!;
      if (quote === '"' || quote === "'") {
        const close = text.indexOf(quote, index + 1);
        const stop = close < 0 ? text.length : close + 1;
        word += text.slice(index, stop);
        index = stop;
      } else {
        word += quote;
        index += 1;
      }
    }
    words.push({ word, end: index });
  }
}

const ASSIGNMENT = /^[A-Za-z_]\w*=/;

/// What the tray names a command by: its call's description, else the command minus stage-setting
/// prefixes: `cd DIR &&` (or `;`), `export X=1 &&`, assign-only parts, and `env` or `X=1` before the
/// program (the whole command if that is all it is).
export function commandLabel(command: BackgroundCommand): string {
  if (command.description) return command.description;
  const text = command.command.trim();
  const work = commandWorkLabel(text);
  if (work) return work;
  let from = 0;
  for (;;) {
    const { words, end } = leadingWords(text, from);
    let staging = false;
    if (end > 0 && words.length > 0) {
      const first = words[0]!.word;
      if (first === "cd" && words.length <= 2) {
        staging = true;
      } else if (first === "export") {
        staging = true;
        for (let i = 1; i < words.length; i += 1) {
          if (!ASSIGNMENT.test(words[i]!.word)) {
            staging = false;
            break;
          }
        }
      } else {
        staging = true;
        for (let i = 0; i < words.length; i += 1) {
          if (!ASSIGNMENT.test(words[i]!.word)) {
            staging = false;
            break;
          }
        }
      }
    }
    if (!staging || !text.slice(end).trim()) break;
    from = end;
  }
  // `env` and assignments before the program; `env` with options stays.
  const { words } = leadingWords(text, from);
  let skip = words[0]?.word === "env" && !words[1]?.word.startsWith("-") ? 1 : 0;
  while (skip < words.length - 1 && ASSIGNMENT.test(words[skip]!.word)) skip += 1;
  const begin = skip > 0 ? words[skip - 1]!.end : from;
  return text.slice(begin).trim() || command.command;
}

/// A background command sending another agent a message (conversation/acpmuxSends.ts) reads like
/// its transcript row: "Sending message to tests", "Sent message to tests", "Couldn't send to
/// tests". Nil otherwise.
export function sendLabel(t: Translate, command: Pick<BackgroundCommand, "command" | "state">): string | undefined {
  const send = acpmuxSend(command.command);
  // Stopped or lost: whether it went is unknown, so the command stays as typed. So does an ended one
  // whose exit status is another command's (`acpmux send … | tail -1`, `… && make`).
  if (!send || (command.state !== "running" && command.state !== "failed" && command.state !== "completed"))
    return undefined;
  if (command.state !== "running" && !send.ownsExit) return undefined;
  const key = command.state === "running" ? "send.sending" : command.state === "failed" ? "send.failed" : "send.sent";
  return t(key, { target: send.target });
}

const newestFirst = (a: BackgroundCommand, b: BackgroundCommand) =>
  (b.startedAt ?? -Infinity) - (a.startedAt ?? -Infinity);

/// Running commands newest first, then finished ones newest first.
export function splitCommands(commands: readonly BackgroundCommand[]): {
  running: BackgroundCommand[];
  finished: BackgroundCommand[];
} {
  const running: BackgroundCommand[] = [];
  const finished: BackgroundCommand[] = [];
  let runningSorted = true;
  let prevRunning = Infinity;
  let finishedSorted = true;
  let prevFinished = Infinity;
  for (let i = 0; i < commands.length; i += 1) {
    const command = commands[i]!;
    const started = command.startedAt ?? -Infinity;
    if (command.state === "running") {
      if (runningSorted && started > prevRunning) runningSorted = false;
      prevRunning = started;
      running.push(command);
    } else {
      if (finishedSorted && started > prevFinished) finishedSorted = false;
      prevFinished = started;
      finished.push(command);
    }
  }
  if (!runningSorted && running.length > 1) running.sort(newestFirst);
  if (!finishedSorted && finished.length > 1) finished.sort(newestFirst);
  return { running, finished };
}

/// A command that serves: a dev server, static file server or backend.
const SERVER_COMMAND = new RegExp(
  [
    String.raw`\b(?:npm|pnpm|yarn|bun)\s+(?:run\s+)?(?:dev|start|serve|preview|storybook)\b`,
    String.raw`\b(?:vite(?!\s+build)|next\s+(?:dev|start)|astro\s+dev|nuxt\s+dev|remix\s+dev|wrangler\s+dev|vercel\s+dev)\b`,
    String.raw`\b(?:rails\s+s(?:erver)?|manage\.py\s+runserver|flask\s+run|uvicorn|gunicorn|hypercorn|fastapi\s+(?:dev|run))\b`,
    String.raw`\b(?:http\.server|http-server|live-server|webpack(?:-dev-server|\s+serve)|storybook\s+dev|expo\s+start)\b`,
    String.raw`\b(?:php\s+-S|hugo\s+server|jekyll\s+serve|docusaurus\s+start|mkdocs\s+serve|deno\s+task\s+dev)\b`,
  ].join("|"),
);
/// A port the command names: `--port 3000`, `--port=3000`, `PORT=3000`, `localhost:3000`, `-p 3000`
/// (server commands only), `http.server 8000`, `runserver 8000`.
const PORT_FLAG = /(?:^|\s)--port[= ](\d{2,5})\b/g;
const PORT_ENV = /\bPORT=(\d{2,5})\b/g;
const PORT_HOST = /\b(?:localhost|127\.0\.0\.1|0\.0\.0\.0|\[::1?\]):(\d{2,5})\b/g;
const PORT_PY = /\b(?:http\.server|runserver)\s+(?:[\w.]+:)?(\d{2,5})\b/g;
const SHORT_PORT = /(?:^|\s)-p\s+(\d{2,5})\b/g;

const PORT_FLAG_TEST = /(?:^|\s)--port[= ]\d{2,5}\b/;
const PORT_ENV_TEST = /\bPORT=\d{2,5}\b/;
const PORT_HOST_TEST = /\b(?:localhost|127\.0\.0\.1|0\.0\.0\.0|\[::1?\]):\d{2,5}\b/;
const PORT_PY_TEST = /\b(?:http\.server|runserver)\s+(?:[\w.]+:)?\d{2,5}\b/;

/// Whether `command` serves: a server command or one naming a port (see `serverOf`).
export const servesCommand = (command: string): boolean =>
  SERVER_COMMAND.test(command) ||
  (command.includes("--port") && PORT_FLAG_TEST.test(command)) ||
  (command.includes("PORT=") && PORT_ENV_TEST.test(command)) ||
  (command.includes(":") && PORT_HOST_TEST.test(command)) ||
  (command.includes("server") && PORT_PY_TEST.test(command));

export type SessionInfoServer = SessionInfoProcess & {
  /// The port acpmux saw served first (`preview`), then named ports in order; empty if none (the
  /// default port is never guessed).
  readonly ports: readonly number[];
};

function collectPorts(pattern: RegExp, command: string, ports: number[], seen?: Set<number>): Set<number> | undefined {
  pattern.lastIndex = 0;
  let match: RegExpExecArray | null;
  let portSet = seen;
  while ((match = pattern.exec(command)) !== null) {
    const port = Number(match[1]);
    if (port > 0 && port < 65536) {
      if (portSet) {
        if (!portSet.has(port)) {
          portSet.add(port);
          ports.push(port);
        }
      } else if (!ports.includes(port)) {
        ports.push(port);
        if (ports.length >= 16) portSet = new Set(ports);
      }
    }
  }
  return portSet;
}

/// `process` as a server, else undefined. A process acpmux saw serve a page is one whatever its command.
export function serverOf(process: SessionInfoProcess): SessionInfoServer | undefined {
  const command = process.command;
  const server = process.preview !== undefined || SERVER_COMMAND.test(command);
  let ports: number[] | undefined;
  let seen: Set<number> | undefined;
  if (process.preview) ports = [process.preview.port];
  if (command.includes("--port")) {
    ports ??= [];
    seen = collectPorts(PORT_FLAG, command, ports, seen);
  }
  if (command.includes("PORT=")) {
    ports ??= [];
    seen = collectPorts(PORT_ENV, command, ports, seen);
  }
  if (command.includes(":")) {
    ports ??= [];
    seen = collectPorts(PORT_HOST, command, ports, seen);
  }
  if (command.includes("server")) {
    ports ??= [];
    seen = collectPorts(PORT_PY, command, ports, seen);
  }
  if (server && command.includes("-p")) {
    ports ??= [];
    collectPorts(SHORT_PORT, command, ports, seen);
  }
  if (!server && (!ports || ports.length === 0)) return undefined;
  return { ...process, ports: ports ?? [] };
}

/// The address of `port` on `server`: the page acpmux saw served when it matches (scheme and path
/// kept), else localhost.
export function serverUrl(server: SessionInfoServer, port: number): string {
  return server.preview?.port === port ? server.preview.url : `http://localhost:${port}`;
}

/// Splits processes into running servers and the rest; an ended server counts as a finished
/// background task.
export function splitServers(processes: readonly SessionInfoProcess[]): {
  servers: SessionInfoServer[];
  tasks: SessionInfoProcess[];
} {
  const servers: SessionInfoServer[] = [];
  const tasks: SessionInfoProcess[] = [];
  for (const process of processes) {
    const server = process.state === "running" ? serverOf(process) : undefined;
    if (server) servers.push(server);
    else tasks.push(process);
  }
  return { servers, tasks };
}

const served = (command: BackgroundCommand, serving: ReadonlySet<string>) =>
  command.processId !== undefined && serving.has(command.processId);

/// What Session Info lists: running servers under Servers, every other command under Background
/// tasks (`backgroundCommands` gets all processes, so a transcript task a server stands for isn't repeated).
export function sessionInfoLists(
  processes: readonly SessionInfoProcess[],
  transcript: readonly SummaryBackgroundTask[],
  listed: boolean,
): { servers: SessionInfoServer[]; tasks: BackgroundCommand[] } {
  const servers = splitServers(processes).servers;
  const all = backgroundCommands(processes, transcript, listed);
  if (servers.length === 0) return { servers, tasks: all };
  const serving = new Set<string>();
  for (let i = 0; i < servers.length; i += 1) serving.add(servers[i]!.id);
  const tasks: BackgroundCommand[] = [];
  for (let i = 0; i < all.length; i += 1) {
    const command = all[i]!;
    if (!served(command, serving)) tasks.push(command);
  }
  return { servers, tasks };
}

/// Session Info section a background command opens (App.tsx `openCommands`, `openTrayCommand`):
/// Background tasks while any command runs (dev servers included), else Subagents. `running` counts
/// servers, as the running line does.
export function backgroundSection(running: readonly BackgroundCommand[]): "tasks" | "subagents" {
  return running.length > 0 ? "tasks" : "subagents";
}
