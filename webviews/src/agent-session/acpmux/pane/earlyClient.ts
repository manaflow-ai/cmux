// The pane's client, started before the pane's first render instead of in the effect after it.
//
// After a restart the boot script has the handshake's answer and the socket's open long before the
// bundle runs (chatSnapshot/earlyOpen.ts), but the client that asks `initialize` and the chat's attach
// was built only by the pane's effect (paneSnapshot.ts `connectHost`), after React's first render of
// the whole pane: about 150 ms later on a fleet VM, with the answer then read behind the next render
// (Leo, 2026-11-22: "get that gui agent chat sped up to be nearly as fast as the terminal coming
// back"). Here the same connect (`AcpmuxDirectClient.connect`, same arguments) starts as soon as the
// bundle has run, so the attach crosses the link while the pane renders. The effect's first connect
// takes this client instead of building one: its listener gets the newest snapshot the client gave
// meanwhile, then every one after it.
//
// Only the plain case starts early: a page the boot script asked for (the app's page after a restart
// or a new tab's load), whose handshake names the app's transport and an existing chat. Every other
// page, and every later connect, goes as before. A client nobody took is closed.
import { AcpmuxDirectClient, type AcpmuxHostConfig } from "../direct";
import { BridgeSocket } from "../bridgeSocket";
import { postNative } from "../native";
import { earlyReadyWaits, EARLY_OPEN_FRESH_MS } from "../chatSnapshot/earlyOpen";
import { readHostTail } from "../tailCache";

type Connect = typeof AcpmuxDirectClient.connect;
type ConnectArgs = Parameters<Connect>;
type Listener = ConnectArgs[1];
type Snapshot = Parameters<Listener>[0];
type OnLost = NonNullable<ConnectArgs[2]>;
type HiddenTurnListener = NonNullable<ConnectArgs[7]>;

/// What the early start needs of the page, replaceable in a test.
export type EarlyClientDeps = {
  /// Whether the boot script's handshake is there to take (earlyOpen.ts `earlyReadyWaits`).
  waits: () => boolean;
  /// The pane's first handshake (`ready`, no params), as `connectHost` asks it.
  ready: () => Promise<unknown>;
  connect: Connect;
  openSocket: () => WebSocket;
  readTail: (sessionId: string) => void;
  /// How long an untaken start is kept before it is closed.
  keepMs: number;
};

const pageDeps: EarlyClientDeps = {
  // A page that answers `ready` itself (callNative.ts `cmuxAcpmuxActions`) has no boot handshake to take.
  waits: () => !window.cmuxAcpmuxActions?.ready && earlyReadyWaits(),
  ready: () => postNative<unknown>("ready", {}),
  connect: (...args) => AcpmuxDirectClient.connect(...args),
  openSocket: () => new BridgeSocket() as unknown as WebSocket,
  readTail: (sessionId) => void readHostTail(sessionId).catch(() => undefined),
  keepMs: EARLY_OPEN_FRESH_MS,
};

/// The handshake asked early, and the client built on its answer when the answer was the plain case.
export type EarlyHandshake = {
  /// The handshake's answer (or its refusal), as `callNative("ready")` gives it.
  ready: Promise<unknown>;
  /// The early client for the handshake's answer `host`, when one was built on that very object and it
  /// is still connected or connecting; it then stands in for `AcpmuxDirectClient` in the pane's connect.
  /// Undefined otherwise: the pane connects as before, and an early client that was built is closed.
  clientFor(host: unknown): { connect: Connect } | undefined;
  /// The connect attempt that took this ended. A client it did not take is closed; `again` (the
  /// effect was cancelled before it connected, as a remount does) leaves the start for the next taker.
  settle(again: boolean): void;
};

type Started = {
  ready: Promise<unknown>;
  host?: unknown;
  connected?: Promise<AcpmuxDirectClient>;
  listener?: Listener;
  onLost?: OnLost;
  hidden?: HiddenTurnListener;
  /// Hidden turns given before a listener was there, in order.
  heldHidden: Parameters<HiddenTurnListener>[0][];
  /// The newest snapshot given before a listener was there.
  held?: Snapshot;
  lost: boolean;
  adopted: boolean;
  closed: boolean;
  taken: boolean;
  keep?: ReturnType<typeof setTimeout>;
  /// Waiters of `earlyRows`: called once the chat's attach answered here, or it never will.
  rowsWaiters: (() => void)[];
  /// No attach answer is coming to this start before a pane takes it (not a plain chat, a failed
  /// connect, a lost socket, a closed start).
  noRows: boolean;
};

let started: Started | undefined;

/// How long the pane's first render waits for the early attach's rows (`earlyRows`). From the
/// restart harness (scripts/measure/restart-settled-linux.sh): on a local link the answer is there
/// within about 20 ms of the bundle's run, and the render it saves costs about 85 ms; on a link with
/// a round trip of 50 ms or more it comes later than this, and the pane renders as it did before.
export const EARLY_ROWS_WAIT_MS = 40;

/// The attach answered: this snapshot is the chat as acpmux has it, not a page still waiting.
function attached(snapshot: Snapshot | undefined): snapshot is Snapshot {
  return snapshot?.chatAttached === true && snapshot.chatRead === true;
}

function rowsSettled(start: Started): void {
  for (const done of start.rowsWaiters.splice(0)) done();
}

function noRows(start: Started): void {
  start.noRows = true;
  rowsSettled(start);
}

function plainChat(host: unknown): host is AcpmuxHostConfig & { sessionId: string } {
  const answer = host as { transport?: unknown; sessionId?: unknown; newSession?: unknown } | null;
  return (
    answer?.transport === "acpmux-bridge" &&
    typeof answer.sessionId === "string" &&
    answer.sessionId !== "" &&
    answer.newSession !== true
  );
}

function close(start: Started): void {
  if (start.closed) return;
  start.closed = true;
  if (start.keep !== undefined) clearTimeout(start.keep);
  start.keep = undefined;
  if (started === start) started = undefined;
  noRows(start);
  // A connect that failed closed its own client (direct.ts `connect`).
  if (!start.adopted) void start.connected?.then((client) => client.close()).catch(() => undefined);
}

function keepFor(start: Started, ms: number): void {
  if (start.keep !== undefined) clearTimeout(start.keep);
  // timeout: the bound past which no pane takes this start; its client is closed, not left running.
  start.keep = setTimeout(() => {
    start.keep = undefined;
    if (!start.taken) close(start);
  }, ms);
}

/// Starts the page's first handshake and, for a plain chat on the app's transport, its client, now.
/// Called once, before the pane's first render (mountModel.tsx). Does nothing on a page the boot
/// script did not ask for, or one that started already.
export function startEarlyClient(deps: EarlyClientDeps = pageDeps): void {
  if (started || !deps.waits()) return;
  const start: Started = {
    ready: deps.ready(),
    heldHidden: [],
    lost: false,
    adopted: false,
    closed: false,
    taken: false,
    rowsWaiters: [],
    noRows: false,
  };
  started = start;
  keepFor(start, deps.keepMs);
  void start.ready.then(
    (host) => {
      if (start.closed) return;
      if (!plainChat(host)) return noRows(start);
      start.host = host;
      // As `connectHost` does before its connect: the client draws the kept tail while it connects.
      deps.readTail(host.sessionId);
      const rewind = (host as { cloudTurnRewind?: unknown }).cloudTurnRewind;
      const hidden: HiddenTurnListener | undefined =
        Array.isArray(rewind) && rewind.every((id) => typeof id === "string")
          ? (state) => {
              if (start.hidden) start.hidden(state);
              else start.heldHidden.push(state);
            }
          : undefined;
      start.connected = deps.connect(
        host,
        (snapshot) => {
          if (start.listener) return start.listener(snapshot);
          start.held = snapshot;
          if (attached(snapshot)) rowsSettled(start);
        },
        () => {
          if (start.onLost) return start.onLost();
          start.lost = true;
          noRows(start);
        },
        deps.openSocket,
        "native",
        undefined,
        undefined,
        hidden,
      );
      // A failed connect is the taker's to hear (`clientFor`); untaken, it is nobody's.
      start.connected.catch(() => noRows(start));
    },
    () => noRows(start),
  );
}

/// Resolves once the early client holds the chat's attach answer (`earlySnapshot` then gives it),
/// or no answer is coming, or `boundMs` passed: whichever is first. At once when nothing started.
/// The pane's first render waits on this while the saved copy covers the page (mountModel.tsx), so
/// its first commit already holds the rows instead of drawing an empty pane and then the chat.
export function earlyRows(boundMs: number = EARLY_ROWS_WAIT_MS): Promise<void> {
  const start = started;
  if (!start || start.closed || start.noRows || start.lost || start.adopted || attached(start.held))
    return Promise.resolve();
  return new Promise((resolve) => {
    // timeout: the bound past which the pane renders without the rows, as it did before.
    const bound = setTimeout(resolve, boundMs);
    start.rowsWaiters.push(() => {
      clearTimeout(bound);
      resolve();
    });
  });
}

/// The attach answer the early client holds for the pane that has not taken it yet: what the pane's
/// first render draws (App.tsx). Not taken here: the pane's connect gets it again, as its listener's
/// first snapshot. Undefined when there is none, or the client is lost or closed.
export function earlySnapshot(): Snapshot | undefined {
  const start = started;
  if (!start || start.closed || start.lost || start.adopted) return undefined;
  return attached(start.held) ? start.held : undefined;
}

/// The early handshake for the pane's first connect, once (again after a `settle(true)`); undefined
/// when none started or it was closed.
export function takeEarlyHandshake(): EarlyHandshake | undefined {
  const start = started;
  if (!start || start.closed || start.taken) return undefined;
  start.taken = true;
  if (start.keep !== undefined) clearTimeout(start.keep);
  start.keep = undefined;
  return {
    ready: start.ready,
    clientFor(host) {
      const connected = start.connected;
      // Lost before the pane took it: that socket is gone, and the pane's own connect says so.
      if (!connected || start.closed || start.lost || start.adopted || host !== start.host) return undefined;
      return {
        connect: (_host, listener, onLost, _openSocket, _gitRoute, _wire, _carried, hidden) => {
          start.adopted = true;
          start.onLost = onLost;
          start.hidden = hidden;
          start.listener = listener;
          const held = start.held;
          start.held = undefined;
          if (held) listener(held);
          if (hidden) for (const state of start.heldHidden.splice(0)) hidden(state);
          return connected;
        },
      };
    },
    settle(again) {
      if (start.adopted) {
        if (started === start) started = undefined;
        return;
      }
      if (!again) return close(start);
      // A remount takes it in the same task; an unmount for good leaves it to this bound.
      start.taken = false;
      keepFor(start, 0);
    },
  };
}

/// Drops the start without closing anything (tests).
export function resetEarlyClient(): void {
  if (started?.keep !== undefined) clearTimeout(started.keep);
  started = undefined;
}
