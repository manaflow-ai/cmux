import { peerLinkFailure, peerLinkFailureShows } from "./hostLine";

/// A refused handshake offering Restart acpmux (`details.restartAcpmux`): another binary's daemon
/// holds this app's acpmux socket; the app may replace it on a click.
export function offersAcpmuxRestart(error: unknown): boolean {
  const details = (error as { details?: unknown } | null)?.details;
  return !!details && typeof details === "object" && (details as { restartAcpmux?: unknown }).restartAcpmux === true;
}

// Catch-all host errors carry retryable=false (no layer classified them); during a relaunch they
// are recoverable and stay quiet until the normal error deadline.
const UNCLASSIFIED_HOST_CODES = new Set(["cmux.page.failed", "native.failed"]);

export function hostFailureUnclassified(error: unknown): boolean {
  const code = (error as { code?: unknown } | null)?.code;
  return typeof code === "string" && UNCLASSIFIED_HOST_CODES.has(code);
}

/// A host update handoff or lost transport is still recovering. A definite host refusal (missing
/// binary, stopped daemon, unsupported machine, untrusted folder) keeps its instructions. Older
/// bridges may omit retryability on socket failures: only errors without an owned code fall back
/// to recovery. Never infer from the translated message or the restart gate.
export function hostIsReconnecting(error: unknown): boolean {
  const fields = error as {
    code?: unknown;
    retryable?: unknown;
    details?: { reconnecting?: unknown };
    data?: { retryable?: unknown };
  } | null;
  if (fields?.details?.reconnecting === true) return true;
  // The chat's machine is reconnecting (acpmux `peer_unreachable`/`peer_disconnected`): acpmux
  // retries on its own and the request was not sent (hostLine.ts).
  if (peerLinkFailure(error)) return true;
  // acpmux marks a refusal a retry clears (`data.retryable`; direct.ts keeps `data`).
  if (fields?.data?.retryable === true) return true;
  if (fields?.code === "native.not_connected" || fields?.code === "native.timed_out") return true;
  if (hostFailureUnclassified(error)) return true;
  if (typeof fields?.retryable === "boolean") return fields.retryable;
  if (typeof fields?.code === "string") return false;
  return fields?.code === undefined;
}

/// A handshake refused because a reply would pass one message (`message.too_large`: a chat too
/// large to open, on an acpmux before #28754). Asking again gets the same reply, so the pane never
/// retries on its own; the line's Retry still asks (Leo, 2026-10-31: "this is completely hardlocked bc of message size").
export function hostRefusedTooLarge(error: unknown): boolean {
  return (error as { reason?: unknown } | null)?.reason === "message.too_large";
}

/// Whether the failure is one the pane clears by itself by asking again, so the person has nothing
/// to do: a lost or never-opened connection, a chat's machine that is reconnecting or rebooting, an
/// agent service that is starting or stopped (`hostIsReconnecting`). Not a chat too large to open
/// (asking again gets the same reply), not another build's acpmux holding this app's socket
/// (`restartOffered`: only Restart agent service clears it), not a refusal that waits on the person
/// (an untrusted folder, acpmux missing). Such a failure draws nothing (HostError.tsx), however long
/// it lasts (Leo, 2026-11-12: "it should just automatically do stuff"; cmux#60478, a
/// brief forwarded as his, unverified, on "The agent service stopped. Retry": "retry on its own").
/// Only a chat whose machine is unreachable is said past SELF_RETRY_SAID_MS (`troubleForMs`): that
/// machine is the person's to bring back, and its line names it (hostLine.ts).
export function hostSelfRetrying(error: unknown, restartOffered: boolean, troubleForMs = 0): boolean {
  if (!hostIsReconnecting(error) || hostRefusedTooLarge(error) || restartOffered) return false;
  return troubleForMs < SELF_RETRY_SAID_MS || !peerLinkFailure(error);
}

/// How long the pane asks at its quick pace (`nextRetryDelay`) before slowing to one ask per
/// REFUSED_RETRY_MAX_MS. Two minutes, like a machine's link (hostLine.ts PEER_LINK_DEADLINE_MS): a
/// restart, handoff or short drop ends well inside it.
export const SELF_RETRY_SAID_MS = 120_000;

/// What the handshake loop does after a failed handshake, or a connection lost soon after
/// connecting: ask again after `waitMs`, or stop. It never gives up on this app's own agent service
/// (cmux#60478: "retry on its own", unverified): quick pace until SELF_RETRY_SAID_MS of trouble,
/// then `slow`, at most REFUSED_RETRY_MAX_MS apart (an hour costs ~120 asks, not the 1 800 of
/// cmux#49148). A slow pane asks at once on `HOST_WAKE_EVENTS`: window shown or focused, network
/// back, or the host reporting an agent service change. Leo, 2026-11-24, "dead hang loops": bounded
/// in rate, not in time. Only a too-large chat stops.
///
/// A Cloud chat whose machine is paused (`asleep`, cloudSleep.ts `cloudChatAsleep`) rests: no timer,
/// no "Reconnecting…", no failure line. Asking cannot reach it (and must not wake it), so the pane
/// keeps the chat shown and asks only when the machine wakes: a send or keystroke (cloudWake.ts), or
/// the app reads it live (cmux#57136: "this has reconnecting very often… are we not pausing this vm when the agent isn't active?").
export type HostRetryStep = { kind: "retry"; waitMs: number; slow?: true } | { kind: "stop" } | { kind: "rest" };

export function hostRetryStep(state: {
  error: unknown;
  troubleForMs: number;
  waitMs: number;
  asleep?: boolean;
}): HostRetryStep {
  const { error, troubleForMs, waitMs } = state;
  if (hostRefusedTooLarge(error)) return { kind: "stop" };
  if (state.asleep) return { kind: "rest" };
  if (troubleForMs < SELF_RETRY_SAID_MS) return { kind: "retry", waitMs };
  return { kind: "retry", waitMs: Math.max(waitMs, REFUSED_RETRY_MAX_MS), slow: true };
}

/// After a connection lost `upForMs` after connecting: reconnect after `waitMs`. A daemon that
/// accepts and drops the pane every time slows, once trouble has lasted SELF_RETRY_SAID_MS and the
/// connection did not stay up (CONNECTION_STABLE_MS), to one ask per REFUSED_RETRY_MAX_MS, never
/// none. A connection that stayed up reconnects at once. A paused Cloud machine's chat rests (`asleep`).
export function lostRetryStep(state: {
  troubleForMs: number;
  upForMs: number;
  waitMs: number;
  asleep?: boolean;
}): HostRetryStep {
  const { troubleForMs, upForMs, waitMs } = state;
  if (state.asleep) return { kind: "rest" };
  if (upForMs >= CONNECTION_STABLE_MS || troubleForMs < SELF_RETRY_SAID_MS) return { kind: "retry", waitMs };
  return { kind: "retry", waitMs: Math.max(waitMs, REFUSED_RETRY_MAX_MS), slow: true };
}

/// Whether a pane that would ask again (`step` a retry) waits to be shown instead: one nobody sees sets no
/// timer and asks on its next `visibilitychange` to visible (`hostWakeAsks`), with the chat it held
/// (direct.ts `CarriedChat`). direct.ts's own reconnect waits the same way (`scheduleReconnect`).
///
/// Leo, 2026-12-01: "but the rendering shouldn't affect them". A hidden chat that lost its link asked
/// again within 250 ms to 10 s, and each ask was a host lookup (`_acpmux/status`, about 700 KB on a busy
/// Mac), a person-key enroll and a reread of the chat it missed. A chat page out of sight reads slowly, so
/// acpmux cut it again for falling behind, and the loop ran all day while every chat in it was idle:
/// 30 to 60 such asks a minute and hundreds of MB of answers per 10 minutes on one Mac, the daemon, the
/// app and the renderers busy for chats waiting on capacity. A chat nobody sees needs no link: the
/// sidebar, notifications and approvals have their own. A send waiting for the link (`sendHeld`,
/// sendWhenReady.ts `sendsHeldForHost`) still asks at once, hidden or not.
export function retryWaitsForShow(step: HostRetryStep, hidden: boolean, sendHeld = false): boolean {
  return hidden && !sendHeld && step.kind === "retry";
}

/// A definite refusal heard on a `reconnect` handshake, which never starts a daemon (cx-6bgzj):
/// this app's agent service stopped (`AgentPaneHostError.daemonStopped` on a host still calling it
/// a refusal), or any refusal the host did not mark recovering. The next ask is the starting
/// `ready` handshake (what the removed Retry button sent), so a stopped service restarts with no
/// click; that ask's own refusal is the one the pane may say. Not a too-large chat, another build
/// on the socket (Restart is the person's), or a machine link (acpmux reconnects it).
export function reconnectRefusalStarts(error: unknown, restartOffered: boolean): boolean {
  if (hostRefusedTooLarge(error) || restartOffered || peerLinkFailure(error)) return false;
  return !hostIsReconnecting(error) && !hostPlannedRestart(error);
}

/// Events that make a slow pane ask now (`hostRetryStep` `slow`): on `document`,
/// `visibilitychange` (only to visible); on `window`, `focus`, `online`, `acpmux-host-status` (host's
/// word on a restore), and `acpmux-daemon-answered` (this app's acpmux answered a lookup, AgentPaneView
/// `observeAcpmuxAnswers`: the daemon is back). A persisted `pageshow` can also restore a lost Cloud bridge.
export const HOST_WAKE_EVENTS = {
  document: ["visibilitychange"],
  window: ["focus", "online", "pageshow", "acpmux-host-status", "acpmux-daemon-answered"],
} as const;

/// Whether a wake event makes a slow pane ask now: never while hidden (the next `visibilitychange`
/// to visible asks), never while an attempt or restart runs. `acpmux-daemon-answered` asks once per
/// slow spell (`answerSpent`): two slow panes whose daemon answers lookups but fails connections
/// would otherwise wake each other forever; the slow timer still asks. A person's event (shown,
/// focused, online) asks again. `stopped`: the pane is in its slow spell.
/// A paused Cloud machine (`asleep`) is never asked here: focus would only fail; its wake asks
/// (`hostRetryStep` `rest`).
export function hostWakeAsks(state: {
  event: string;
  stopped: boolean;
  connecting: boolean;
  hidden: boolean;
  answerSpent: boolean;
  asleep?: boolean;
}): boolean {
  if (!state.stopped || state.connecting || state.hidden || state.asleep) return false;
  return state.event !== "acpmux-daemon-answered" || !state.answerSpent;
}

/// When the pane's trouble began after a connection lost `upForMs` after connecting: one that
/// stayed up CONNECTION_STABLE_MS ended the last trouble, so this starts now; a sooner loss keeps
/// the first start, so a daemon that drops the pane after every connect still reaches the bound
/// above (each connect cleared `failingSince`, so the clock never got there).
export function troubleSinceAfterLoss(since: number | undefined, upForMs: number, now: number): number {
  return upForMs >= CONNECTION_STABLE_MS || since === undefined ? now : since;
}

/// How long handshakes may keep failing while the host is recovering (update handoff, daemon
/// starting or restarting, a start that lost the lock race) before the pane says so. Until then it
/// shows nothing: no card, header status or button (Leo, 2026-10-29: "Stop showing nonsense on load").
/// 25 s: a daemon after an update answered 10 s after the first failed handshake in the logged
/// timeline (#27283), so past 25 s is a failure. Retries continue past it; a connect clears the line.
export const HOST_ERROR_DEADLINE_MS = 25_000;

/// Whether a failed handshake is said (one line above the composer) after failing for
/// `failingForMs`. A refusal the host cannot recover from (acpmux missing, another build's daemon,
/// a refused chat) is said at once; a recovery only after the deadline. An unreachable chat machine
/// is said only once the person can act (hostLine.ts `peerLinkFailureShows`): never while slow or
/// restarting, else after two minutes.
///
/// `asleep`: the machine is a Cloud machine the account says is paused or resuming; never said
/// unreachable. `reconnectAsk`: the failed handshake was a `reconnect`, which never starts a daemon;
/// its definite refusal is not said, since the starting handshake that follows (`reconnectRefusalStarts`)
/// clears a stopped service and says anything else.
export function hostErrorShows(
  error: unknown,
  failingForMs: number,
  asleep: (peer: string | undefined) => boolean = () => false,
  reconnectAsk = false,
): boolean {
  const peer = peerLinkFailure(error);
  if (peer) return peerLinkFailureShows(peer, failingForMs, asleep(peer.peer));
  if (reconnectAsk && reconnectRefusalStarts(error, offersAcpmuxRestart(error))) return false;
  return !hostIsReconnecting(error) || failingForMs >= HOST_ERROR_DEADLINE_MS;
}

/// The wait before the next handshake. Looking for a daemon is cheap: while the host recovers it
/// is asked again within 2 s; a refusal waiting on the person backs off to one ask per 30 s, never
/// stopping, so one the host clears itself (daemon back after a reboot) is found within 30 s.
export const REFUSED_RETRY_MAX_MS = 30_000;

/// A chat on screen asks again within 500 ms for the first 10 s of a recovery (a restart or
/// handoff usually ends sooner), so it returns within half a second of acpmux answering. Asking is
/// one connect from the app's host (`acpmux-bridge`, Swift AgentPaneTransport); a hidden chat or a
/// recovery past 10 s keeps 2 s.
///
/// A page opening its own WebSocket (`browserSocket`: dev slot's `acpmux-websocket`) keeps 2 s too:
/// Chromium delays each WebSocket open by 1-5 s × 2^min(failed, 16) / 65536 (network
/// WebSocketPerProcessThrottler, failures counted over 2-4 min), so ~25 refused opens in 10 s delay
/// the successful one by 1-5 s (first-load bench, 10 s drop: 791 -> 2618 ms).
export const QUICK_RETRY_MAX_MS = 500;
export const QUICK_RETRY_WINDOW_MS = 10_000;

export function quickRetry({
  shown,
  failingForMs,
  browserSocket = false,
}: {
  shown: boolean;
  failingForMs: number;
  browserSocket?: boolean;
}): boolean {
  return shown && !browserSocket && failingForMs < QUICK_RETRY_WINDOW_MS;
}

export function nextRetryDelay(delay: number, recovering: boolean, quick = false): number {
  return Math.min(delay * 2, recovering ? (quick ? QUICK_RETRY_MAX_MS : 2_000) : REFUSED_RETRY_MAX_MS);
}

/// The first wait before a reconnect.
export const RETRY_FIRST_MS = 250;
/// How long a connection stays up before its loss restarts the backoff. A sooner drop (daemon
/// crashing after attach, a socket the bridge replaces, a liveness check giving up) was no
/// recovery: the pane reconnected every 250 ms and redrew the chat each time (Leo's NIGHTLY,
/// 2026-11-12: "this loop is just so fundamentally stupid").
export const CONNECTION_STABLE_MS = 30_000;
/// Longest wait between reconnects to a daemon that keeps dropping the pane soon after connect
/// (same as direct.ts `RECONNECT_MAX_MS`).
export const FLAP_RETRY_MAX_MS = 10_000;

/// The wait before reconnecting after a connection lost `upForMs` after connecting, with backoff
/// at `delay`, and the next backoff. Only a connection that stayed up restarts the backoff
/// (agent-pane-reconnect-loop.test.ts).
export function lostRetryDelay(delay: number, upForMs: number): { wait: number; next: number } {
  // Capped too: handshakes before a first connect may have backed off far past it (long outage).
  const wait =
    upForMs >= CONNECTION_STABLE_MS ? RETRY_FIRST_MS : Math.min(Math.max(delay, RETRY_FIRST_MS), FLAP_RETRY_MAX_MS);
  return { wait, next: Math.min(wait * 2, FLAP_RETRY_MAX_MS) };
}

/// One retry wait: `step` scaled to 50-100% (home-channels DaemonGate.tsx). Tabs restored over one
/// daemon lose it together; unjittered they would retry in lockstep.
export function jitteredDelay(step: number, random: () => number = Math.random): number {
  return Math.round(step * (0.5 + random() / 2));
}

/// What the handshake loop does around a Restart acpmux.
export type AcpmuxRestartHooks = {
  cancelRetries(): void;
  /// The card's in-flight state.
  changed(restarting: boolean): void;
  connected(): boolean;
  /// Asks the host again now, as Retry does.
  ask(): void;
};

/// How long the pane waits on the app's Restart acpmux before asking the host anyway.
export const RESTART_DEADLINE_MS = 25_000;

/// The pane's Restart acpmux. While one runs no handshake may start (``mayAsk``), neither the
/// automatic retry nor a queued Retry, so the old daemon is not asked while it shuts down. When it
/// ends, one handshake runs unless a client connected. A second click while running does nothing.
export class AcpmuxRestartGate {
  private running = false;

  /// Whether a handshake may start now.
  mayAsk(): boolean {
    return !this.running;
  }

  async run(stop: () => Promise<unknown>, hooks: AcpmuxRestartHooks): Promise<void> {
    if (this.running) return;
    this.running = true;
    hooks.cancelRetries();
    hooks.changed(true);
    let deadline: ReturnType<typeof setTimeout> | undefined;
    try {
      // An app that never answers the restart (hung, reply lost) must not hold the pane on
      // "Restarting…" with handshakes barred: past RESTART_DEADLINE_MS the gate opens and the pane asks
      // again; its line becomes the wait's or failure's, which offer Restart.
      await Promise.race([
        stop(),
        new Promise<void>((resolve) => {
          deadline = setTimeout(resolve, RESTART_DEADLINE_MS);
        }),
      ]);
    } catch {
      // The app answers `{stopped: false}` or fails; either way the pane asks again below.
    } finally {
      if (deadline !== undefined) clearTimeout(deadline);
      this.running = false;
      hooks.changed(false);
      if (!hooks.connected()) hooks.ask();
    }
  }
}

/// What the host says while acpmux restores its chats after a start (`restoring`): milliseconds
/// waited so far, as of `at` (this page's `Date.now()` when heard).
export type HostRestoring = { waitedMs: number; at: number };

/// The host's word on a restore in progress, from the `acpmux-host-status` event detail or a
/// refused handshake's `details` (`{restoring: {waitedMs}}`); undefined when none (a missing, null
/// or malformed `restoring` ends one).
export function readHostRestoring(source: unknown, at: number): HostRestoring | undefined {
  const restoring = (source as { restoring?: unknown } | null | undefined)?.restoring;
  const waited = (restoring as { waitedMs?: unknown } | null | undefined)?.waitedMs;
  if (typeof waited !== "number" || !Number.isFinite(waited) || waited < 0) return undefined;
  return { waitedMs: waited, at };
}

/// A refused handshake during a planned acpmux restart (`details.handoff`: update handoff, start
/// under way, build-home adoption). It ends when the restarted daemon answers, so the pane says
/// nothing. Any other failed attempt means the link is down.
export function hostPlannedRestart(error: unknown): boolean {
  return (error as { details?: { handoff?: unknown } } | null)?.details?.handoff === true;
}

/// The quiet chip the pane shows while it gets its chat back on its own (Leo, 2026-11-08: "it
/// fixes itself"). It follows the connection's state, never a clock (Leo, 2026-11-22: "surely we can
/// think of better fixes than random timing which can shift"): `linkDown` is set when an attempt to
/// connect failed for real (App.tsx: a refusal that is not `hostPlannedRestart`, or one the host made
/// while it restores) and cleared by the connect that follows. A dropped socket alone says nothing:
/// its reconnect usually lands, and only its failure is a down link. While it is down the chip says
/// "Restoring sessions… m:ss" when the host says acpmux restores its chats, else "Reconnecting…", for
/// as long as it lasts, with no button (Leo, 2026-11-22, on the Restart agent service row: "this is
/// unactionable"). A failure the pane already says (`failureShown`: a refusal said at once, such as
/// another build's acpmux on the socket) is never covered by "Reconnecting…": the person needs its
/// Restart now. The restore chip still shows over it, since the host says it only while acpmux restores.
export function hostRecoveryLine(state: {
  linkDown?: boolean;
  restoring?: HostRestoring;
  failureShown?: boolean;
  now: number;
}): { kind: "restoring"; waitedMs: number } | { kind: "reconnecting" } | undefined {
  const { linkDown, restoring, failureShown, now } = state;
  if (!linkDown) return undefined;
  if (restoring) return { kind: "restoring", waitedMs: restoring.waitedMs + Math.max(0, now - restoring.at) };
  if (failureShown) return undefined;
  return { kind: "reconnecting" };
}
