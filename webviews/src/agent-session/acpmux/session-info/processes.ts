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
import { useCallback, useEffect, useMemo, useRef, useState } from "react";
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
  };
}

/// The chat's processes from a `process/list` reply, in start order.
export function processesOf(reply: unknown, sessionId: string): SessionInfoProcess[] {
  const list = (reply as { processes?: unknown } | undefined)?.processes;
  return (Array.isArray(list) ? list : []).flatMap((value) => {
    const process = processOf(value, sessionId);
    return process ? [process] : [];
  });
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
  const index = processes.findIndex((known) => known.id === process.id);
  return index < 0 ? [...processes, process] : processes.map((known, at) => (at === index ? process : known));
}

/// What the pane's acpmux client offers for them.
export type ProcessSource = {
  /// With `recent`: the running ones, the `recent` that ended last and those that ended in the last
  /// `endedWithin` ms, the reply saying `recent`, `omitted` and `endedBefore` (direct.ts
  /// `listProcesses`); a reply without `recent` is the whole list.
  /// `windowOnly`: an acpmux that does not read `recent` answers `{windowless: true}`, never the
  /// whole list (a read made ahead of need, `useProcessRegistry` `warm`).
  listProcesses(sessionId: string, recent?: number, endedWithin?: number, windowOnly?: boolean): Promise<unknown>;
  /// The processes the tool calls `calls` started, however old (direct.ts `listProcessCalls`).
  /// Absent or failing, the registry holds the whole list.
  listProcessCalls?(sessionId: string, calls: readonly string[]): Promise<readonly unknown[]>;
  /// The next older page of a `recent` read, by the last reply's `endedBefore` (direct.ts
  /// `listOlderProcesses`): Session Info's finished list reads it as it scrolls to its end.
  listOlderProcesses?(sessionId: string, recent: number, endedBefore: number): Promise<unknown>;
  /// Registers the `process_update` listener; returns its removal.
  watchProcesses(listener: (process: unknown) => void): () => void;
};

/// What the registry says of a chat: its processes, and whether a `process/list` answered for it
/// (without one, only the updates since the subscription are known). `omitted`: how many of the
/// chat's processes it does not hold (`RegistryWindow`), each one ended and started by no call of
/// the window's `calls`, so a count of the whole history is the held one's plus `omitted`
/// (`backgroundRowCount`). None while it holds the whole list.
export type ProcessRegistry = {
  processes: readonly SessionInfoProcess[];
  listed: boolean;
  omitted?: number;
  /// Reads the next older page of the ended ones it left out (`PROCESS_LIST_OLDER`), once at a
  /// time; present while `omitted` is and the source can read one. Session Info's finished list
  /// calls it as its end comes into view, so a god chat's history is read only as far as a person
  /// scrolls, never on open.
  loadOlder?: () => void;
};

const NO_PROCESSES: ProcessRegistry = { processes: [], listed: false };

/// Ended processes a chat's page holds beside every running one while no list of the whole history
/// shows (direct.ts `listProcesses` `recent`, `useProcessRegistry`). Session Info reads the same
/// window, its counts adding `omitted`, and pages back by `PROCESS_LIST_OLDER`; the summary card's
/// task list and the Background tasks panel read the whole history while they are open.
export const PROCESS_LIST_RECENT = 500;

/// How many ended processes an older page reads (`ProcessRegistry.loadOlder`): a few screens of
/// Session Info's finished list, one bounded reply.
export const PROCESS_LIST_OLDER = 200;

/// `state` with an older page's records (`reply`, ended before `state.endedBefore`) before the ones
/// it holds, in start order as the page started them earlier, each id once; `omitted` and
/// `endedBefore` the page's, less every held record the page left out (as `recentState`).
export function olderState(
  state: RegistryState,
  reply: { processes?: unknown; omitted?: unknown; endedBefore?: unknown },
): RegistryState {
  const sessionId = state.sessionId;
  if (!sessionId || !state.partial) return state;
  const have = new Set(state.processes.map((process) => process.id));
  const page = processesOf(reply, sessionId).filter((process) => !have.has(process.id));
  const endedBefore = typeof reply.endedBefore === "number" ? reply.endedBefore : undefined;
  let omitted = typeof reply.omitted === "number" ? reply.omitted : 0;
  if (endedBefore !== undefined) for (const process of state.processes) if (leftOut(process, endedBefore)) omitted -= 1;
  return {
    sessionId,
    listed: state.listed,
    partial: true,
    processes: page.length > 0 ? [...page, ...state.processes] : state.processes,
    omitted: Math.max(0, omitted),
    ...(endedBefore === undefined ? {} : { endedBefore }),
  };
}

/// What the registry holds while no list of the chat's whole history shows: every running process,
/// the `PROCESS_LIST_RECENT` that ended last, every one that ended in the last `endedWithin` ms
/// (the tray's linger, App.tsx), and every process the tool calls `calls` started (the
/// transcript's background tasks and a subagent view's calls), read again as `calls` grows.
/// Every process the registry has once held stays held for the chat, so nothing the tray shows
/// goes; `omitted` counts the rest.
export type RegistryWindow = { readonly calls: readonly string[]; readonly endedWithin: number };

type RegistryState = ProcessRegistry & {
  sessionId?: string;
  /// Held under a window: `omitted` and `endedBefore` are the reply's, kept current.
  partial?: boolean;
  /// acpmux's split (`endedBefore`): every ended process not held ended before it.
  endedBefore?: number;
  /// The chat's last list on this page, drawn while its fresh one is read (`rememberedRegistry`).
  cached?: true;
};

/// How many chats' last lists a source keeps for a reopen.
const REMEMBERED_CHATS = 16;

/// Each source's chats' last lists, newest last: Session Info reopened on a chat draws its last
/// list on the first frame and reads the fresh one behind it (stale-while-revalidate), as acpmux's
/// own window cache answers that read without walking the history (`hub/processes.rs`
/// `WindowCache`). Leo: "dam this is slow as shit on the sesion info".
const REMEMBERED = new WeakMap<ProcessSource, Map<string, RegistryState>>();

function rememberedRegistry(source: ProcessSource | undefined, sessionId: string | undefined) {
  return source && sessionId ? REMEMBERED.get(source)?.get(sessionId) : undefined;
}

function rememberRegistry(source: ProcessSource, sessionId: string, state: RegistryState) {
  let chats = REMEMBERED.get(source);
  if (!chats) REMEMBERED.set(source, (chats = new Map()));
  chats.delete(sessionId);
  chats.set(sessionId, { ...state, cached: true });
  for (const oldest of chats.keys()) {
    if (chats.size <= REMEMBERED_CHATS) break;
    chats.delete(oldest);
  }
}

/// `record` was left out of the recent reply: it ended before the split (a process ends once, so
/// a new one ends after it).
const leftOut = (record: SessionInfoProcess, endedBefore: number | undefined) =>
  endedBefore !== undefined && record.state !== "running" && (record.endedAt ?? 0) < endedBefore;

/// `records` arrived for chat `state` (updates or a calls read): each replaces its old record or is
/// added last; one the recent reply left out leaves `omitted`. Same state if nothing changed.
export function arriveProcesses(state: RegistryState, records: readonly SessionInfoProcess[]): RegistryState {
  let processes = state.processes;
  let omitted = state.omitted ?? 0;
  let index: Map<string, number> | undefined;
  for (const record of records) {
    index ??= new Map(processes.map((process, at) => [process.id, at]));
    const at = index.get(record.id);
    if (at !== undefined) {
      if (processes[at] === record) continue;
      processes = processes.map((known, slot) => (slot === at ? record : known));
      continue;
    }
    if (state.partial && leftOut(record, state.endedBefore)) omitted = Math.max(0, omitted - 1);
    index.set(record.id, processes.length);
    processes = [...processes, record];
  }
  if (processes === state.processes) return state;
  return { ...state, processes, ...(state.partial ? { omitted } : {}) };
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
  const replied = new Set(listed.map((process) => process.id));
  const processes = [...replayProcessUpdates(listed, pending)];
  const have = new Set(processes.map((process) => process.id));
  for (const record of [...held, ...called])
    if (!have.has(record.id)) {
      have.add(record.id);
      processes.push(record);
    }
  const endedBefore = typeof reply.endedBefore === "number" ? reply.endedBefore : undefined;
  let omitted = typeof reply.omitted === "number" ? reply.omitted : 0;
  for (const process of processes) if (!replied.has(process.id) && leftOut(process, endedBefore)) omitted -= 1;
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
  const called = new Set(calls);
  const held = (process: SessionInfoProcess) =>
    process.state === "running" ||
    keep.has(process.id) ||
    (process.toolCallId !== undefined && called.has(process.toolCallId)) ||
    (process.endedAt ?? 0) >= now - endedWithin;
  const ended = state.processes.flatMap((process, at) => (held(process) ? [] : [{ process, at }]));
  ended.sort((a, b) => (a.process.endedAt ?? 0) - (b.process.endedAt ?? 0) || a.at - b.at);
  const dropped = ended.slice(0, Math.max(0, ended.length - PROCESS_LIST_RECENT));
  if (dropped.length === 0) return { ...state, partial: true, omitted: 0 };
  const gone = new Set(dropped.map(({ process }) => process.id));
  const endedBefore = (ended[dropped.length]?.process.endedAt ?? 0) || undefined;
  return {
    ...state,
    processes: state.processes.filter((process) => !gone.has(process.id)),
    partial: true,
    omitted: dropped.length,
    ...(endedBefore === undefined ? {} : { endedBefore }),
  };
}

/// Sources whose acpmux reads no window (`recent`): read ahead of need never again on this page.
const WINDOWLESS = new WeakSet<ProcessSource>();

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
  /// Read the window ahead of need too (Session Info can open here): its counts are there on the
  /// panel's first frame. Only a window, and only from an acpmux that reads one: never the whole list.
  warm = false,
): ProcessRegistry {
  const [state, setState] = useState<RegistryState>(() => rememberedRegistry(source, sessionId) ?? NO_PROCESSES);
  // A source that could not read a window, for this chat: read whole from then on.
  const [refused, setRefused] = useState<string>();
  const windowed = window !== undefined && source?.listProcessCalls !== undefined && refused !== sessionId;
  const running = state.sessionId === sessionId && state.processes.some((process) => process.state === "running");
  // The chat whose registry was read once since it opened. A quiet chat is read once on open, so a
  // command still running from an earlier turn is in the composer hat before the next send, not
  // brought in a beat after the composer cleared (Leo, 2026-11-24:
  // "composer hat seems to be getting a lot of flickers recently. it needs to stay tight like the
  // composer"). If nothing runs, the read ends: a quiet chat holds no subscription.
  const [openRead, setOpenRead] = useState<string>();
  const opening = sessionId !== undefined && openRead !== sessionId;
  // A source whose acpmux answered a window read without `recent`: no read ahead from it again.
  const [windowless, setWindowless] = useState(() => !!source && WINDOWLESS.has(source));
  const ahead = warm && windowed && !windowless && !(source && WINDOWLESS.has(source));
  const on = live || running || opening || ahead;
  // Only ahead of need: the read must stay a window (`windowOnly`).
  const aheadOnly = ahead && !live && !running && !opening;
  // The window's calls as of now, for a read in flight; and the calls read for the chat so far.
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
    // Read once per new list, not per render; a remembered list is not one this view saw.
    if (state.sessionId === sessionId && !state.cached && seenRunning.current.read !== state.processes) {
      seenRunning.current.read = state.processes;
      for (const process of state.processes) if (process.state === "running") seenRunning.current.ids.add(process.id);
    }
  }, [windowCalls, endedWithin, sessionId, windowed, state]);
  // The chat's list as read, kept for the next open (`REMEMBERED`).
  useEffect(() => {
    if (source && sessionId && state.sessionId === sessionId && state.listed && !state.cached)
      rememberRegistry(source, sessionId, state);
  }, [source, sessionId, state]);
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
          reply = (await source.listProcesses(
            sessionId,
            PROCESS_LIST_RECENT,
            endedWithinRef.current,
            aheadOnly,
          )) as typeof reply;
        } catch {
          return settle();
        }
        if (!current) return;
        if ((reply as { windowless?: unknown } | undefined)?.windowless === true) {
          WINDOWLESS.add(source);
          setWindowless(true);
          return settle();
        }
        // Read whole: an acpmux without `recent` answered its whole list.
        if (reply?.recent !== PROCESS_LIST_RECENT || !readCalls) return whole(reply);
        // Read the transcript's calls before showing the list, so a shell it names never shows first as
        // the transcript's and then as the registry's.
        const called: SessionInfoProcess[] = [];
        for (let round = 0; round < 8; round += 1) {
          const unasked = calls.current.filter((call) => !asked.current.calls.has(call));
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
        const recent = reply;
        setState((known) => {
          const mine = known.sessionId === sessionId ? known : undefined;
          // After the whole list: only what this view saw run stays beside the window.
          // A remembered list is replaced whole: its running rows may have ended since.
          const held = mine?.cached
            ? []
            : mine?.partial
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
    // `calls` and `endedWithin` are refs, read when the list is: a new call is read below. `aheadOnly`
    // is read as the effect starts: a change of it alone needs no new read.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [source, sessionId, on, windowed, windowless]);
  // Calls the transcript shows that were not read yet (older rows read, a subagent's view opened):
  // their processes, which join what the registry holds.
  const partial = windowed && state.sessionId === sessionId && state.partial === true;
  const shownCalls = window?.calls;
  useEffect(() => {
    if (!partial || !source?.listProcessCalls || !sessionId || !shownCalls) return;
    const unasked = shownCalls.filter((call) => !asked.current.calls.has(call));
    if (unasked.length === 0) return;
    const book = asked.current;
    for (const call of unasked) book.calls.add(call);
    source.listProcessCalls(sessionId, unasked).then(
      (records) => {
        const arrived = records.flatMap((value) => {
          const process = processOf(value, sessionId);
          return process ? [process] : [];
        });
        setState((known) => (known.sessionId === sessionId ? arriveProcesses(known, arrived) : known));
      },
      () => {
        for (const call of unasked) book.calls.delete(call);
        setRefused(sessionId);
      },
    );
  }, [partial, source, sessionId, shownCalls]);
  // One older page at a time, for the chat it was asked for; a refusal stops paging for the chat
  // (the counts stay whole: `omitted`).
  const older = useRef<{ sessionId?: string; busy: boolean; refused: boolean }>({ busy: false, refused: false });
  const readOlder = source?.listOlderProcesses?.bind(source);
  const before = state.sessionId === sessionId && state.partial ? state.endedBefore : undefined;
  const loadOlder = useCallback(() => {
    if (!readOlder || !sessionId || before === undefined) return;
    if (older.current.sessionId !== sessionId) older.current = { sessionId, busy: false, refused: false };
    const book = older.current;
    if (book.busy || book.refused) return;
    book.busy = true;
    readOlder(sessionId, PROCESS_LIST_OLDER, before).then(
      (reply) => {
        book.busy = false;
        setState((known) =>
          known.sessionId === sessionId && known.endedBefore === before
            ? olderState(known, reply as Parameters<typeof olderState>[1])
            : known,
        );
      },
      () => {
        book.busy = false;
        book.refused = true;
      },
    );
  }, [readOlder, sessionId, before]);
  const pages = readOlder !== undefined && before !== undefined && (state.omitted ?? 0) > 0;
  const registry = useMemo(() => (pages ? { ...state, loadOlder } : state), [pages, state, loadOlder]);
  if (state.sessionId !== sessionId) return rememberedRegistry(source, sessionId) ?? NO_PROCESSES;
  // The whole list read after a window: no count is added.
  return registry;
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
  /// Epoch ms, for its elapsed time.
  startedAt?: number;
  endedAt?: number;
  /// The page it serves, from the registry (`SessionInfoProcess.preview`).
  preview?: ProcessPreview;
};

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
  const described = new Map(transcript.flatMap((task) => (task.description ? [[task.id, task.description]] : [])));
  const fromRegistry = processes.map((process): BackgroundCommand => ({
    id: process.id,
    command: process.command,
    ...(process.toolCallId && described.has(process.toolCallId)
      ? { description: described.get(process.toolCallId) }
      : process.description
        ? { description: process.description }
        : {}),
    ...(process.subagent ? { subagent: process.subagent } : {}),
    ...(process.workflowAgent ? { workflowAgent: process.workflowAgent } : {}),
    state: PROCESS_STATE[process.state] ?? "stopped",
    processId: process.id,
    startedAt: process.startedAt,
    ...(process.toolCallId ? { toolCallId: process.toolCallId } : {}),
    ...(process.endedAt !== undefined ? { endedAt: process.endedAt } : {}),
    ...(process.preview ? { preview: process.preview } : {}),
  }));
  const known = new Set(processes.flatMap((process) => (process.toolCallId ? [process.toolCallId] : [])));
  const fromTranscript = transcript
    .filter((task) => !known.has(task.id) && !(listed && task.state === "running"))
    .map((task): BackgroundCommand => ({
      id: task.id,
      command: task.command,
      ...(task.description ? { description: task.description } : {}),
      state:
        task.state === "running" && task.startedAt !== undefined && now - task.startedAt > UNCONFIRMED_RUNNING_MS
          ? "stopped"
          : task.state,
      toolCallId: task.id,
      ...(task.startedAt !== undefined ? { startedAt: task.startedAt } : {}),
    }));
  return [...fromRegistry, ...fromTranscript];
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
    const names = words.map(({ word }) => word);
    const staging =
      end > 0 &&
      names.length > 0 &&
      ((names[0] === "cd" && names.length <= 2) ||
        (names[0] === "export" && names.slice(1).every((word) => ASSIGNMENT.test(word))) ||
        names.every((word) => ASSIGNMENT.test(word)));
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
  return {
    running: commands.filter((command) => command.state === "running").sort(newestFirst),
    finished: commands.filter((command) => command.state !== "running").sort(newestFirst),
  };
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
const PORTS = [
  /(?:^|\s)--port[= ](\d{2,5})\b/g,
  /\bPORT=(\d{2,5})\b/g,
  /\b(?:localhost|127\.0\.0\.1|0\.0\.0\.0|\[::1?\]):(\d{2,5})\b/g,
  /\b(?:http\.server|runserver)\s+(?:[\w.]+:)?(\d{2,5})\b/g,
];
const SHORT_PORT = /(?:^|\s)-p\s+(\d{2,5})\b/g;

/// Whether `command` serves: a server command or one naming a port (see `serverOf`).
export const servesCommand = (command: string): boolean =>
  SERVER_COMMAND.test(command) || PORTS.some((pattern) => command.match(pattern) !== null);

export type SessionInfoServer = SessionInfoProcess & {
  /// The port acpmux saw served first (`preview`), then named ports in order; empty if none (the
  /// default port is never guessed).
  readonly ports: readonly number[];
};

/// `process` as a server, else undefined. A process acpmux saw serve a page is one whatever its command.
export function serverOf(process: SessionInfoProcess): SessionInfoServer | undefined {
  const command = process.command;
  const server = SERVER_COMMAND.test(command) || process.preview !== undefined;
  const ports = new Set<number>(process.preview ? [process.preview.port] : []);
  for (const pattern of server ? [...PORTS, SHORT_PORT] : PORTS)
    for (const match of command.matchAll(pattern)) {
      const port = Number(match[1]);
      if (port > 0 && port < 65536) ports.add(port);
    }
  if (!server && ports.size === 0) return undefined;
  return { ...process, ports: [...ports] };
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

/// Ids of running servers: Session Info lists them under Servers, never Background tasks.
const servingIds = (processes: readonly SessionInfoProcess[]): ReadonlySet<string> =>
  new Set(splitServers(processes).servers.map((server) => server.id));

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
  const serving = servingIds(processes);
  return {
    servers,
    tasks: backgroundCommands(processes, transcript, listed).filter((command) => !served(command, serving)),
  };
}

/// Session Info section a background command opens (App.tsx `openCommands`, `openTrayCommand`):
/// Background tasks while any command runs (dev servers included), else Subagents. `running` counts
/// servers, as the running line does.
export function backgroundSection(running: readonly BackgroundCommand[]): "tasks" | "subagents" {
  return running.length > 0 ? "tasks" : "subagents";
}
