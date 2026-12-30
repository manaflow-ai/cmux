// "Run on a bigger machine" (RunElsewhere.tsx): a chat's slow command runs again on a machine the
// person connected, at the same commit with the same changes, and streams its output back under
// the row. acpmux does the work (`_acpmux/run_elsewhere/plan|start`, cmux-tui
// crates/acpmux/src/run_elsewhere.rs); this module holds what the rows share: when the chip
// shows, the client the rows call, and one small store of each row's run, keyed by tool call, so
// a run's change re-renders only its own row.
import { createContext, useCallback, useSyncExternalStore } from "react";

let offerOn = false;
const offerListeners = new Set<() => void>();
let offerListenersSnapshot: (() => void)[] | null = null;
const RUN_IN_BACKGROUND_RE = /"run_in_background"\s*:\s*true/;
const DECODE_STREAM_OPTS = { stream: true } as const;

function notifyOfferListeners(): void {
  const size = offerListeners.size;
  if (size === 0) return;
  if (size === 1) {
    offerListeners.values().next().value!();
    return;
  }
  let snapshot = offerListenersSnapshot;
  if (snapshot === null) {
    snapshot = Array.from(offerListeners);
    offerListenersSnapshot = snapshot;
  }
  for (let i = 0; i < snapshot.length; i += 1) {
    const listener = snapshot[i]!;
    if (offerListeners.has(listener)) listener();
  }
}

/** The host pushed the theme (`runElsewhere`): only `true` turns the "Run on a bigger machine" offer
 * on. Off by default: Leo, 2026-11-30, said to stop showing that line, so no chip, no timer and no
 * plan request until the host sends `true`. */
export function configureRunElsewhere(value: unknown): void {
  const next = value === true;
  if (next === offerOn) return;
  offerOn = next;
  notifyOfferListeners();
}

const subscribeOffer = (listener: () => void) => {
  offerListeners.add(listener);
  offerListenersSnapshot = null;
  return () => {
    if (offerListeners.delete(listener)) offerListenersSnapshot = null;
  };
};
const offerSnapshot = () => offerOn;

/** Whether the "Run on a bigger machine" offer is on (it is off by default). */
export const useRunElsewhereOn = (): boolean => useSyncExternalStore(subscribeOffer, offerSnapshot, offerSnapshot);

/** How long a command runs before the chip offers to move it; a big fetch acpmux says to offer at
 * once (`offerNow`, acpmux `run_elsewhere::offer_now`) gets it from its start. */
export const RUN_ELSEWHERE_AFTER_MS = 20_000;

/** One machine acpmux knows: connected and reached by ssh (`ok`), or why not. */
export interface RunMachine {
  name: string;
  ok: boolean;
  why?: string;
}

/** One tracked file the changes carry; `secret` ones stay unless the person sends them. */
export interface RunFile {
  path: string;
  status: string;
  secret: boolean;
}

/** What a run would send (`_acpmux/run_elsewhere/plan`). */
export interface RunPlan {
  eligible: boolean;
  why?: string;
  machines: RunMachine[];
  /** What the command downloads, when it is a big fetch (acpmux `run_elsewhere::fetch_kind`). */
  fetch?: "npm" | "pip" | "cargo" | "docker" | "model";
  /** Offer the run from the command's start: a big fetch and a machine that can take it now. */
  offerNow?: boolean;
  tree?: {
    /** The repository the other machine fetches, without a login. */
    origin: string;
    base: string;
    prefix: string;
    files: RunFile[];
    untracked: string[];
    untrackedTotal: number;
    patchBytes: number;
    digest: string;
  };
}

/** A background task's output read (`_acpmux/bg/output`). */
export interface RunOutput {
  data: string;
  nextByte: number;
  /** Every byte the task has written so far. */
  totalBytes?: number;
  state: string;
  exitCode?: number | null;
}

/** The daemon calls a run makes; App.tsx binds them to the pane's client and chat. */
export interface RunElsewhereClient {
  plan(command: string): Promise<RunPlan>;
  /** Whether to offer `command` at once (`_acpmux/run_elsewhere/plan` with `offerOnly`, which reads no
   * tree). Absent: every command waits {@link RUN_ELSEWHERE_AFTER_MS}. */
  offerNow?(command: string): Promise<boolean>;
  start(command: string, machine: string, digest: string, sendSecrets: string[]): Promise<{ id: string }>;
  output(taskId: string, fromByte: number): Promise<RunOutput>;
  stop(taskId: string): Promise<unknown>;
}

/** One row's run: loading, then a one-line note (the command stays here, or nothing can take it),
 * or choosing (the panel is open), then running and ended. */
export type RunState =
  | { phase: "loading" }
  /** `retry`: the answer may change (no machine yet, a lost connection), so the chip stays. */
  | { phase: "note"; text: string; retry?: boolean }
  | { phase: "choosing"; plan: RunPlan; machine?: string; send: string[]; error?: string; starting?: boolean }
  | {
      phase: "running" | "ended";
      machine: string;
      taskId: string;
      output: string;
      /** The next byte of the task's output to read: a row shown again goes on from here. */
      read?: number;
      /** The reads' decoder, holding a character split across two reads while the row is away. */
      decoder?: TextDecoder;
      exitCode?: number | null;
      state?: string;
    };

/** Whether this app's host relays the run's requests. It answers for the whole page (every chat
 * of this pane goes through one host), so once it refused, no row offers the run again. */
let hostRelays = true;

/** The rows' store: each tool call's run, a listener set per tool call, and whether the host
 * relays the run's requests at all. */
export class RunElsewhereStore {
  private runs = new Map<string, RunState>();
  private listeners = new Map<string, Set<() => void>>();
  private listenersSnapshots = new Map<string, (() => void)[]>();
  private relayListeners = new Set<() => void>();
  private relayListenersSnapshot: (() => void)[] | null = null;
  /** A chat opened after the host refused starts knowing it. */
  private relaying = hostRelays;
  /** Each tool call's `offerNow` answer, asked once per row. */
  private offers = new Map<string, boolean>();

  offerNow(toolCallId: string): boolean | undefined {
    return this.offers.get(toolCallId);
  }

  setOfferNow(toolCallId: string, offer: boolean) {
    this.offers.set(toolCallId, offer);
  }

  /** False once the pane's host refused to relay a plan: the chip shows on no row after that. */
  relays(): boolean {
    return this.relaying;
  }

  /** The host refused the run's requests: every chip goes, the asking row keeps its note. */
  hostRefused() {
    hostRelays = false;
    if (!this.relaying) return;
    this.relaying = false;
    const size = this.relayListeners.size;
    if (size === 0) return;
    if (size === 1) {
      this.relayListeners.values().next().value!();
      return;
    }
    let snapshot = this.relayListenersSnapshot;
    if (snapshot === null) {
      snapshot = Array.from(this.relayListeners);
      this.relayListenersSnapshot = snapshot;
    }
    for (let i = 0; i < snapshot.length; i += 1) {
      const listener = snapshot[i]!;
      if (this.relayListeners.has(listener)) listener();
    }
  }

  subscribeRelays(listener: () => void): () => void {
    this.relayListeners.add(listener);
    this.relayListenersSnapshot = null;
    return () => {
      if (this.relayListeners.delete(listener)) this.relayListenersSnapshot = null;
    };
  }

  get(toolCallId: string): RunState | undefined {
    return this.runs.get(toolCallId);
  }

  set(toolCallId: string, state: RunState | undefined) {
    if (state) this.runs.set(toolCallId, state);
    else this.runs.delete(toolCallId);
    const set = this.listeners.get(toolCallId);
    if (!set) return;
    const size = set.size;
    if (size === 0) return;
    if (size === 1) {
      set.values().next().value!();
      return;
    }
    let snapshot = this.listenersSnapshots.get(toolCallId);
    if (!snapshot) {
      snapshot = Array.from(set);
      this.listenersSnapshots.set(toolCallId, snapshot);
    }
    for (let i = 0; i < snapshot.length; i += 1) {
      const listener = snapshot[i]!;
      if (set.has(listener)) listener();
    }
  }

  subscribe(toolCallId: string, listener: () => void): () => void {
    let set = this.listeners.get(toolCallId);
    if (!set) this.listeners.set(toolCallId, (set = new Set()));
    set.add(listener);
    this.listenersSnapshots.delete(toolCallId);
    return () => {
      if (set.delete(listener)) this.listenersSnapshots.delete(toolCallId);
      if (set.size === 0) this.listeners.delete(toolCallId);
    };
  }
}

export interface RunElsewhere {
  client: RunElsewhereClient;
  store: RunElsewhereStore;
}

/** Absent where nothing can run elsewhere (Quick Chat, a Cloud or remote chat, the gallery's plain rows). */
export const RunElsewhereContext = createContext<RunElsewhere | undefined>(undefined);

const NOOP = () => undefined;
const NONE = () => NOOP;

/** Tool call `toolCallId`'s run, re-read only when it changes. */
export function useRun(runs: RunElsewhere | undefined, toolCallId: string): RunState | undefined {
  const store = runs?.store;
  const subscribe = useCallback(
    (listener: () => void) => (store ? store.subscribe(toolCallId, listener) : NONE()),
    [store, toolCallId],
  );
  const read = useCallback(() => store?.get(toolCallId), [store, toolCallId]);
  // The same read serves a server render (renderToString), which has no store to wait on.
  return useSyncExternalStore(subscribe, read, read);
}

/** Whether the pane's host relays the run's requests, re-read when it refuses one. */
export function useHostRelays(runs: RunElsewhere | undefined): boolean {
  const store = runs?.store;
  const subscribe = useCallback((listener: () => void) => (store ? store.subscribeRelays(listener) : NONE()), [store]);
  const read = useCallback(() => store?.relays() ?? false, [store]);
  return useSyncExternalStore(subscribe, read, read);
}

/** Back to a fresh page: stores made from now on take the host as relaying (tests, the gallery). */
export function resetHostRelays() {
  hostRelays = true;
}

/** Whether a shell call went to the background: acpmux tracks it as a background task, or the
 * harness started it there (Claude's Bash `run_in_background`, in its raw input). A background
 * command already leaves the chat free, so it is never offered another machine. */
export function inBackground(tool: { background?: unknown; inputSummary?: string }): boolean {
  if (tool.background) return true;
  return tool.inputSummary ? RUN_IN_BACKGROUND_RE.test(tool.inputSummary) : false;
}

/** When the chip shows: a shell call with a command line, still running in the foreground, from
 * `startedAt` + {@link RUN_ELSEWHERE_AFTER_MS}, or from `startedAt` when acpmux said to offer it at
 * once (`offerNow`). Undefined when it never does (not a shell, ended, in the background, no start). */
export function chipDueAt(tool: {
  kind?: string;
  command?: string;
  startedAt?: number;
  running: boolean;
  background?: boolean;
  offerNow?: boolean;
}): number | undefined {
  if (
    tool.kind !== "execute" ||
    !tool.command?.trim() ||
    !tool.running ||
    tool.background ||
    tool.startedAt === undefined
  )
    return undefined;
  return tool.offerNow ? tool.startedAt : tool.startedAt + RUN_ELSEWHERE_AFTER_MS;
}

/** The machine a panel picks first: the one chosen last time if it can still take the run, else
 * the first that can. */
export function firstMachine(machines: RunMachine[], last?: string): string | undefined {
  let firstOk: string | undefined;
  for (let i = 0; i < machines.length; i += 1) {
    const m = machines[i]!;
    if (!m.ok) continue;
    if (m.name === last) return m.name;
    if (firstOk === undefined) firstOk = m.name;
  }
  return firstOk;
}

/** The most output a run row keeps: its newest bytes, as a terminal's scrollback would. */
export const RUN_OUTPUT_KEEP = 256 * 1024;

/** `output` with `more` appended, trimmed to its newest {@link RUN_OUTPUT_KEEP} characters at a line start. */
export function appendOutput(output: string, more: string): string {
  const next = output + more;
  if (next.length <= RUN_OUTPUT_KEEP) return next;
  const cut = next.length - RUN_OUTPUT_KEEP;
  const line = next.indexOf("\n", cut);
  return next.slice(line < 0 ? cut : line + 1);
}

/** Decode a base64 output chunk as UTF-8 (a split character waits for the next chunk's bytes:
 * the decoder streams). */
export function decodeChunk(decoder: TextDecoder, base64: string): string {
  if (!base64) return "";
  const raw = atob(base64);
  const bytes = new Uint8Array(raw.length);
  for (let i = 0; i < raw.length; i++) bytes[i] = raw.charCodeAt(i);
  return decoder.decode(bytes, DECODE_STREAM_OPTS);
}

/** The wait before the next output read: short while bytes arrive, backing off to 2 s while the
 * command is quiet, so a long silent build costs a read every 2 s. */
export function nextReadDelay(previous: number, gotBytes: boolean): number {
  if (gotBytes) return 250;
  return Math.min(2000, Math.max(250, previous * 2));
}
