import { errorMessage, isHostRefusal, startCancelled, switchFailedText, startErrorMessage } from "./transportErrors";
import { logStartFailure, startFailureCause, startFailureCode, isConnectionLoss } from "./startFailure";
import type { ComposerAttachment } from "./attachments";
import { agentName } from "./agents";
import { harnessProfiles, type HarnessProfiles } from "./harnessProfiles";
import { lastModel } from "./lastPick";
import { harnessFamilyMenu } from "./harnessModes";
import { heldOptionPick, isEffortOption } from "./heldOptions";
import { isTrustRefusal } from "./trustRefusal";
// Outside render: the store reads the pane language when it builds a string.
import { translate as t } from "./i18n";
import { askStartMode, exactStartMode, onStartModeAskAgain, onStartModeKept } from "./startMode";
import {
  HARNESS_MISSING,
  NOT_INSTALLED_REASON,
  ROUTE_REASONS,
  ROUTE_UNAVAILABLE,
  SIGN_IN_REASON,
  SIGN_IN_REQUIRED,
} from "./startRefusal";
import type { AcpmuxRow, AcpmuxSnapshot } from "./model";
import { sentRowContent } from "./direct/queue";

// A harness or model switch as an intent. The pick changes the
// picker, the composer and the session header in the frame it happens: the store records it and
// the pane draws the snapshot through `applySwitch`. acpmux's work (start or reuse an adapter,
// session/new, attach, then the picked model, mode and options) runs behind it. Prompts sent
// before the new session is ready queue on the intent, drawn as the user's message under which
// the turn's Thinking line already runs (no start status, Leo 2026-11-01), and go out in order
// once it is; the composer's Stop hands them back. A newer pick replaces an older one
// (its session, if acpmux already started one, is discarded); a failure hands the queued prompts
// back to the composer, marks the harness in the picker, and offers Retry. While a turn streams,
// a harness pick applies to the next turn: the stream keeps drawing and the next prompt opens the
// new chat. The store outlives a connection, so a reconnect resumes the switch on the new client.
//
// TODO(intents): port onto the IntentStore (webviews/src/protocol/intents, hq48-zero-latency,
// plans/cmux-next/zero-latency.md) once it lands on feat-cmux-next. The plan: one resource,
// "session", so its per-resource FIFO orders the switch before the prompts and picks made during
// it. Kinds: `harness.switch` (apply: the target harness on a new chat; op: leave, session/new,
// attach; supersede and abortSuperseded, an aborted op discarding the session it started),
// `prompt.send` (apply: the queued row; the op resolves once session/prompt is written, not at
// turn end, so later prompts and picks are not held for a turn; onPriorRefused "cancel", whose
// cancellation hands text and attachments back to the composer), `model.set`, `mode.set`,
// `config.set` (apply: the chip; base from the session summary through resync on every client
// snapshot; confirm "event" retired by `receive` when the summary reports the picked value,
// because acpmux echoes no opid). The client is the IntentSender, with link loss mapped to
// ProtocolErrorCode.closed so setSender on reconnect resends. What stays outside the store:
// the deferred phase while a turn streams (the switch op holds the attach until the next
// prompt), the reuse of the empty chat just left, and the prewarm hint.

type Catalog = AcpmuxSnapshot["catalog"];
type Summary = NonNullable<AcpmuxSnapshot["summary"]>;

/// What the store needs from the connected acpmux client (direct.ts implements it).
export type SwitchPort = {
  /// A turn is running in the session the pane shows.
  turnRunning(): boolean;
  /// The shown session: its id, its harness, whether it has nothing in it yet, its folder when a
  /// new chat can start there, its mode and the config options it names (once attached).
  shown():
    | {
        sessionId: string;
        harness?: string;
        model?: string;
        modeId?: string;
        empty: boolean;
        cwd?: string;
        configOptions?: readonly {
          id: string;
          name?: string | null;
          category?: string | null;
          currentValue?: string | null;
          options?: readonly { value: string }[];
        }[];
      }
    | undefined;
  /// `session/new` on `harness`; does not show it.
  create(harness: string, cwd?: string, model?: string): Promise<string | undefined>;
  /// Stops showing the current session (the pane draws the new chat meanwhile).
  leave(): void;
  /// Shows and attaches `sessionId`; undefined when a newer selection won.
  open(sessionId: string): Promise<string | undefined>;
  /// Whether `sessionId` is the chat on screen and attached (direct.ts `shownAndAttached`): an open
  /// that answered undefined although a newer open of the same chat attached it is opened.
  attached?(sessionId: string): Promise<boolean>;
  /// Sends a prompt to the shown session, its optimistic row keyed by `promptId`. `ticket`: the
  /// gesture ticket its send took while the switch held it (`transport.gesture`), sent with it.
  send(text: string, attachments: ComposerAttachment[], promptId: string, ticket?: string): Promise<unknown>;
  setModel(modelId: string): Promise<void>;
  /// `ticket`: the single-use gesture ticket the pick took (transport.gesture), sent with its frame.
  setMode(modeId: string, ticket?: string): Promise<void>;
  setConfig(configId: string, value: string, ticket?: string): Promise<void>;
  /// Ends a session a superseded switch started and nobody used.
  discard(sessionId: string): void;
  /// Tells acpmux a harness is likely next in `cwd`, so its pool can ready a session. A no-op
  /// without support or over a remote-origin connection; never awaited.
  prewarm(harness: string, cwd?: string): void;
  /// The connection can take a prewarm hint (acpmux lists the method and calls it local).
  prewarmSupported(): boolean;
  /// The folder a new chat of this pane starts in now (the start folder, startFolderModel.ts),
  /// undefined for none: where a start the pane refused the folder of starts again.
  startFolder?(): string | undefined;
  /// A new chat starts only with its first send (a chat on another machine, cx-k21v): a pick
  /// before it is remembered, and the send starts the session.
  startsOnSend?(): boolean;
};

/// Injected time, so the debounce is testable and the store never keeps a timer while idle.
export type SwitchClock = { now(): number; schedule(run: () => void, ms: number): () => void };
export const browserSwitchClock: SwitchClock = {
  now: () => (typeof performance === "undefined" ? Date.now() : performance.now()),
  schedule: (run, ms) => {
    const timer = setTimeout(run, ms);
    return () => clearTimeout(timer);
  },
};

/// How long a switch's `session/new` may take before the start fails with Retry. acpmux bounds an
/// agent's start and each start setting by its start budget (90 s by default); past this, the
/// person sees why nothing happens instead of a prompt that never goes (cmux#55755).
export const START_DEADLINE_MS = 120_000;

/// How long the pointer or keyboard rests on a harness before the prewarm hint goes out.
export const PREWARM_DEBOUNCE_MS = 150;
/// The same harness hinted again this soon after its last hint is not sent again (acpmux keeps
/// only the newest hint, so a harness hinted after another one always goes out).
export const PREWARM_REPEAT_MS = 30_000;
/// How often `pickSession` looks again at a start that drew no change.
export const PICK_SESSION_POLL_MS = 50;

export type SwitchConfig = { model?: string; mode?: string; options: Readonly<Record<string, string>> };
/// A prompt the switch holds until its session takes it: its words and the attachments it goes with
/// (a paste's chip, an image), which its row draws from the send on.
export type QueuedSwitchPrompt = { id: string; text: string; attachments: readonly ComposerAttachment[]; at: number };

/// The switch as the pane draws it. A new object on every change (useSyncExternalStore).
export type SwitchView = {
  intent?: {
    id: number;
    harness: string;
    /// Starting: acpmux has not started the session yet. Waiting: it has, and the pane waits for
    /// the next prompt (a turn was streaming at the pick). Failed: it could not start. Trust:
    /// acpmux waits for the folder's trust answer; the switch keeps its prompts until then.
    phase: "starting" | "waiting" | "failed" | "trust";
    /// The pane draws the new chat (false while the old session's turn still streams).
    shown: boolean;
    sessionId?: string;
    error?: string;
    /// The refusal's code (`agent_session.team_vm_blocked`, ...): the failed card's way out.
    code?: string;
    /// A sign-in refusal (`agent_session.sign_in_required`) for a sign-in that expired, not one never made.
    signInExpired?: true;
    /// What actually failed, in one line (startFailure.ts `startFailureCause`): the card's Details.
    cause?: string;
    queued: readonly QueuedSwitchPrompt[];
    config: SwitchConfig;
    cwd?: string;
  };
  /// A model picked in a live session, drawn until the session reports a model change.
  /// `answered`: the agent answered the pick. Until then the pick draws over any model the session
  /// reports, an earlier pick's included (two picks in a row: the first one's report must not draw
  /// as if the second were dropped). Once answered it draws only while the session still reports
  /// `from`, so a model the agent reports under another id never stays masked.
  model?: { sessionId: string; from?: string; model: string; answered?: boolean };
  /// The config options picked in a live session, one per option, each drawn until the session
  /// reports its value. `answered` as for `model`: once the agent answered, it draws only while the
  /// session still reports `from`, so a value set elsewhere (another window, the CLI, a peer) shows as
  /// it is. Each pick is independent of the model pick and of the others (#48444: a Fast pick right
  /// after a level, or a level during a model switch, wiped the pick still in flight, and the chip
  /// showed the old value until the agent answered).
  configs?: readonly ConfigPick[];
  /// The held picks a new chat's switch set on its session as it ended (`run`), each drawn while
  /// the session still reports the value it had before.
  settling?: Settling;
};

/// One live config option pick (`SwitchView.configs`), with the model the session ran when it was
/// made (`modelAt`): a model change resets the level (Codex), so once the agent answered and the
/// session reports another model, the session's own value is the one to draw.
export type ConfigPick = {
  sessionId: string;
  configId: string;
  from?: string;
  value: string;
  answered?: boolean;
  modelAt?: string;
};

/// Whether an answered config pick was overtaken by a model change since it was made.
function modelMoved(pick: ConfigPick, model: string | undefined): boolean {
  return pick.answered === true && pick.modelAt !== undefined && model !== undefined && model !== pick.modelAt;
}

/// What a switch's held picks set on the session it opened, the agent having answered each: the
/// model, the mode and each config option, with the value the session reported before (`from`).
/// The switch ends (its prompts go) as soon as the agent answered, often before the session's own
/// report of the new values arrives; meanwhile each draws over the value it replaced, so a chip
/// goes straight from the held pick to the session's report of it, never back to the start value
/// in between (Leo 2026-11-17: picks "don't randomly change to other things"). Each draws only
/// while the session still reports `from`, as an answered live pick does.
export type Settling = {
  sessionId: string;
  model?: { from?: string; value: string };
  mode?: { from?: string; value: string };
  options: readonly { configId: string; from?: string; value: string }[];
};

type Queued = QueuedSwitchPrompt & {
  attachments: ComposerAttachment[];
  /// The prompt is acknowledged by the port (a Quick Composer may close once it is).
  written?(): void;
  /// The send's gesture, kept as a ticket for this prompt on the port it was taken on: the
  /// harness can take longer to start than the gesture lives (#23031).
  ticket?: { port: SwitchPort; value: Promise<string | undefined> };
  resolve(value: unknown): void;
  reject(error: unknown): void;
};

type Intent = {
  id: number;
  harness: string;
  cwd?: string;
  shown: boolean;
  phase: "starting" | "waiting" | "failed" | "trust";
  sessionId?: string;
  /// The session was the one the pane left (empty, same harness): reused, never discarded.
  reused?: boolean;
  error?: string;
  code?: string;
  signInExpired?: true;
  cause?: string;
  queued: Queued[];
  config: { model?: string; mode?: string; options: Record<string, string> };
  /// Each held mode or config pick's gesture ticket (`mode`, `config:<id>`), the newest pick's.
  tickets: Map<string, Promise<string | undefined>>;
  /// The port a run is in flight on; a reconnect runs again on the new one.
  running?: SwitchPort;
  /// A start again after a connection loss on a port no reconnect has replaced yet
  /// (`retryAfterLoss`); cleared by any new run.
  lossRetry?: { timer: ReturnType<typeof setTimeout>; delay: number };
  done: { resolve(sessionId: string | undefined): void; promise: Promise<string | undefined> };
  /// The switch started in this turn of the event loop: a send in the same turn (the New Tab
  /// page's agent pick and Send) leaves its gesture to the session/new it just sent (#23031).
  startedThisTurn?: boolean;
};

/// The frame a gesture ticket redeems for (ad349, pane-native transport).
export type GestureIntent =
  | { method: "session/set_mode"; params: { modeId: string } }
  | { method: "session/set_config_option"; params: { configId: string; value: string } }
  | { method: "session/prompt"; params: { promptId: string } };

export type SwitchHandlers = {
  /// Puts prompts a failed or cancelled switch held back into the composer: their text, joined
  /// in order, and every attachment they carried, as they were.
  restore?(text: string, attachments: ComposerAttachment[]): void;
  /// A switch's session opened (the host persists it as the tab's session).
  opened?(sessionId: string): void;
  /// A pick the agent refused (a model it would not switch to).
  notice?(text: string): void;
  /// Spends the user's pick gesture with the host (`transport.gesture`) and resolves to its
  /// single-use ticket, bound to `intent`: the exact frame the pick sends later (its method, and
  /// its params without sessionId and _meta). Called in the pick's own handler, while the gesture
  /// is live; a refusal means there was none, and the pick applies without a ticket.
  gesture?(intent: GestureIntent): Promise<string | undefined>;
  /// Keeps the send's gesture for a prompt the switch holds behind the folder's trust question,
  /// so the prompt still goes after Trust (heldPrompt.ts): bound to its `promptId`.
  holdPrompt?(promptId: string): void;
};

function deferred<T>() {
  let resolve!: (value: T) => void;
  const promise = new Promise<T>((done) => (resolve = done));
  return { resolve, promise };
}

/// Whether a live pick (`SwitchView` `model` or `config`) has nothing left to draw on `snapshot`,
/// whose session reports `reported` for it (HarnessSwitch.reconcile). A snapshot with no session
/// yet (a chat still opening) settles nothing.
function settledPick(
  snapshot: Pick<AcpmuxSnapshot, "sessionId">,
  pick: { sessionId: string; from?: string; answered?: boolean } & ({ model: string } | { value: string }),
  reported: string | undefined,
): boolean {
  if (!snapshot.sessionId) return false;
  if (snapshot.sessionId !== pick.sessionId) return true;
  if (reported === undefined) return false;
  const picked = "model" in pick ? pick.model : pick.value;
  return reported === picked || (pick.answered === true && reported !== pick.from);
}

/// `settling` less each pick with nothing left to draw: the session reports a value other than the
/// one the pick replaced (the picked one, or one set elsewhere since), or the pane shows another
/// chat. The same object when nothing changed; undefined once none is left.
function settledPicks(
  snapshot: Pick<AcpmuxSnapshot, "sessionId" | "summary">,
  settling: Settling,
): Settling | undefined {
  if (!snapshot.sessionId) return settling;
  if (snapshot.sessionId !== settling.sessionId) return undefined;
  const summary = snapshot.summary;
  const done = (pick: { from?: string } | undefined, reported: string | undefined) =>
    pick !== undefined && reported !== undefined && reported !== pick.from;
  const model = done(settling.model, summary?.model) ? undefined : settling.model;
  const mode = done(settling.mode, summary?.modes?.currentModeId) ? undefined : settling.mode;
  const options = settling.options.filter(
    (pick) => !done(pick, summary?.configOptions?.find((option) => option.id === pick.configId)?.currentValue),
  );
  if (model === settling.model && mode === settling.mode && options.length === settling.options.length) return settling;
  if (!model && !mode && !options.length) return undefined;
  return { sessionId: settling.sessionId, ...(model && { model }), ...(mode && { mode }), options };
}

export class HarnessSwitch {
  private intent?: Intent;
  private modelPick?: SwitchView["model"];
  private configPicks: readonly ConfigPick[] = [];
  private settling?: Settling;
  private port?: SwitchPort;
  private generation = 0;
  private current: SwitchView = {};
  private listeners = new Set<() => void>();
  /// The session the pane left for the current intent, when it was empty: switching back reuses it.
  private left?: { sessionId: string; harness?: string };
  /// The permission mode last picked or run on each harness in this pane: a switch away and back
  /// (Codex, Claude Code, Codex) starts the new chat on it again, as its model comes back.
  private modes = new Map<string, string>();
  private hintTarget?: string;
  private cancelHint?: () => void;
  private lastHint?: { harness: string; at: number };
  private handlers: SwitchHandlers = {};

  constructor(private readonly clock: SwitchClock = browserSwitchClock) {
    // A pending chat's access chip draws acpmux's kept answer (`applySwitch`): it asks again when
    // the answer may have changed, and draws again when a kept answer changed.
    onStartModeAskAgain(() => {
      const intent = this.intent;
      if (intent && !intent.reused) void askStartMode(intent.harness, intent.cwd);
    });
    onStartModeKept(() => {
      if (this.intent) this.changed();
    });
  }

  readonly subscribe = (listener: () => void) => {
    this.listeners.add(listener);
    return () => this.listeners.delete(listener);
  };
  readonly view = (): SwitchView => this.current;

  /// Drops a live model or config pick once it has nothing left to draw: the session reports the
  /// picked value, the agent answered and the session reports a value other than the one the pick
  /// left (it moved elsewhere: another window, the CLI, a peer, a restart), or the pane shows
  /// another chat (a fork, a new chat in the pane, a chat picked in the list). A pick kept past any
  /// of these drew again over the session's own value the next time the session reported the
  /// value the pick left, after a restore, a reconnect or a return to the chat: the chip named a
  /// model or level the chat no longer ran (Leo 2026-11-11: "switching models between chats, and
  /// then the model picker state gets [messed up]").
  reconcile(snapshot: AcpmuxSnapshot): void {
    const model = this.modelPick && settledPick(snapshot, this.modelPick, snapshot.summary?.model);
    const configs = this.configPicks.filter(
      (pick) =>
        !(
          settledPick(
            snapshot,
            pick,
            snapshot.summary?.configOptions?.find((item) => item.id === pick.configId)?.currentValue,
          ) ||
          (snapshot.sessionId === pick.sessionId && modelMoved(pick, snapshot.summary?.model))
        ),
    );
    const config = configs.length !== this.configPicks.length;
    const settling = this.settling && settledPicks(snapshot, this.settling);
    if (!model && !config && settling === this.settling) return;
    if (model) this.modelPick = undefined;
    if (config) this.configPicks = configs;
    this.settling = settling;
    this.changed();
  }

  /// What the pane does with prompts handed back, opened sessions and refused picks.
  setHandlers(handlers: SwitchHandlers): void {
    this.handlers = handlers;
  }

  /// The client the switch runs on. A switch waiting on a connection runs now.
  connect(port: SwitchPort): void {
    this.port = port;
    const intent = this.intent;
    // A chat on another machine whose start answered on a connection that dropped: the new
    // connection already shows that chat (empty, same agent), so the switch takes it instead of
    // starting again, which the machine refuses (a false failure, cx-k21v).
    if (intent && !intent.sessionId && port.startsOnSend?.()) {
      const shown = port.shown();
      if (shown?.empty && (!shown.harness || shown.harness === intent.harness)) intent.sessionId = shown.sessionId;
    }
    if (intent && intent.phase !== "failed" && intent.phase !== "trust" && !intent.running) void this.run(intent);
  }
  /// The connection dropped: whatever was in flight runs again on the next client.
  disconnect(port?: SwitchPort): void {
    if (port && this.port !== port) return;
    this.port = undefined;
    if (this.intent) this.intent.running = undefined;
  }

  /// Picks `harness` for a new chat, in `cwd`, else in the shown chat's folder (the switch keeps
  /// the project). Draws it now; resolves with the session once it opens (undefined when a newer
  /// pick or a cancel replaced it, or it failed). `deferred`: the pane stays where it is (the New
  /// Tab page, cx-e2aa) and the new chat shows with the next prompt, as a pick during a turn does.
  /// `model`: a model row of `harness` was picked; the new chat starts on it and draws it now.
  /// `options`: config picks made with it (a typed combo's effort and Fast, under their kind's id,
  /// heldOptions.ts), held as a pick during the switch is: applied before the first prompt.
  switchTo(
    harness: string,
    folder?: string | null,
    options: { deferred?: boolean; model?: string; options?: Readonly<Record<string, string>> } = {},
  ): Promise<string | undefined> {
    const previous = this.intent;
    const port = this.port;
    const shownSession = port?.shown();
    // `null`: a new chat with no folder (startFolderModel newChatFolder). acpmux's host fills it; an
    // earlier start's folder never carries over, so one refused folder (a tab's inherited `~`) never
    // becomes the folder of the next start, of this agent or another (cmux#40938).
    // A folder the pane refused (`transport.path_outside_roots`) is never carried either: only a
    // folder the person names again, which goes through the host's folder grant first, starts there.
    const carried = previous ? this.restartFolder(previous) : undefined;
    const cwd =
      folder === null || (folder === undefined && carried === null)
        ? undefined
        : (folder ?? carried ?? shownSession?.cwd);
    const held = Object.entries(options.options ?? {});
    if (previous && previous.harness === harness && previous.phase !== "failed" && previous.cwd === cwd) {
      if (options.model) void this.pickModel(options.model);
      for (const [configId, value] of held) this.pickConfig(configId, value);
      return previous.done.promise;
    }
    // While the shown session's turn streams (or the pane holds a page), the pick applies to the next turn.
    const shown = options.deferred ? false : (previous?.shown ?? !(port?.turnRunning() ?? false));
    // Back to the harness of the session still on screen: there is nothing left to switch. The
    // pick's held options are not sent from here: that session is live, and the composer sends a
    // combo's effort and Fast to it once it reports the picked model (ComposerPickers `crossing`),
    // as a combo in a running chat does. Sending them here as well raced that, and a write still in
    // flight when the model reported went out twice.
    if (!shown && previous && shownSession?.harness === harness) {
      this.cancel();
      if (options.model && options.model !== shownSession.model)
        void this.pickModel(options.model, { sessionId: shownSession.sessionId, model: shownSession.model });
      return Promise.resolve(shownSession.sessionId);
    }
    const done = deferred<string | undefined>();
    const model = options.model ?? (previous?.harness === harness ? previous.config.model : undefined);
    // The harness being left keeps its mode for a switch back: a pending start's pick, else the mode
    // the shown chat of that harness runs on.
    const leftHarness = previous ? previous.harness : shownSession?.harness;
    const leftMode =
      previous?.config.mode ?? (shownSession?.harness === leftHarness ? shownSession?.modeId : undefined);
    if (leftHarness && leftMode) this.modes.set(leftHarness, leftMode);
    // Only a switch back from another harness brings a mode back: a new chat on the harness the pane
    // shows starts on acpmux's start mode, never the shown chat's (agent-pane-start-mode-chip).
    const back = leftHarness === harness ? undefined : this.modes.get(harness);
    const intent: Intent = {
      id: ++this.generation,
      harness,
      cwd,
      shown,
      phase: "starting",
      queued: previous?.queued ?? [],
      // A model or mode picked for one harness does not carry to another; to another folder it does.
      // Back on a harness, its own last mode comes back with it.
      config: {
        ...(previous?.harness === harness ? previous.config : { options: {} }),
        // A model row of this harness picked it, or the caller passed the one last picked on it
        // (`lastOfferedModel`): the new chat starts on that model.
        ...(model ? { model } : {}),
        ...(back ? { mode: back } : {}),
      },
      tickets: previous?.harness === harness ? previous.tickets : new Map(),
      done,
    };
    // The mode it comes back to takes its gesture ticket now, in the pick's own handler.
    if (back) intent.tickets.set("mode", this.takeTicket({ method: "session/set_mode", params: { modeId: back } }));
    if (previous) this.retire(previous, false);
    this.modelPick = undefined;
    this.configPicks = [];
    this.settling = undefined;
    this.intent = intent;
    // Each held option takes its gesture ticket now, in the pick's own handler.
    for (const [configId, value] of held) this.holdConfig(intent, configId, value);
    if (shown && shownSession && !previous) {
      this.left = shownSession.empty ? { sessionId: shownSession.sessionId, harness: shownSession.harness } : undefined;
      port?.leave();
    }
    // Back to the empty chat the pane just left on that harness: it is reused as it is.
    if (shown && this.left && this.left.harness === harness) {
      intent.sessionId = this.left.sessionId;
      intent.reused = true;
    }
    this.cancelHintTimer();
    this.changed();
    // Before session/new: acpmux's answer as its rules stand when the chat is asked for.
    if (!intent.reused) void askStartMode(intent.harness, intent.cwd);
    intent.startedThisTurn = true;
    this.clock.schedule(() => (intent.startedThisTurn = false), 0);
    void this.run(intent);
    return done.promise;
  }

  /// A prompt sent from the composer. Returns undefined when no switch holds it (the caller sends
  /// it as usual), else a promise that settles as the send would.
  /// `promptId`: a seeded prompt's own id (its host ticket is bound to it, cx-k21v gap 4).
  /// `byPerson`: the person's own Enter or click sent it, so its gesture may become the prompt's
  /// ticket; a seeded or scripted send takes none. The caller passes false for a send that carries
  /// a seeded prompt's own id (its host ticket is bound to it), even when it passes an id.
  /// `bound`: the ticket the composer bound to `promptId` at the Enter or click of a send it held
  /// for its files (Composer `onBindSendGesture`). The prompt goes with it and asks for no other:
  /// the host may have no grant left by now (a pasted image's upload spends it).
  send(
    text: string,
    attachments: ComposerAttachment[] = [],
    written?: () => void,
    promptId?: string,
    byPerson = false,
    bound?: Promise<string | undefined>,
  ): Promise<unknown> | undefined {
    let intent = this.intent;
    if (!intent) return undefined;
    // After a failure, sending is retrying with this prompt.
    const restarts = intent.phase === "failed";
    if (restarts) {
      void this.switchTo(intent.harness, this.restartFolder(intent), { deferred: !intent.shown });
      intent = this.intent!;
    }
    const { promise, resolve, reject } = (() => {
      let resolve!: (value: unknown) => void;
      let reject!: (error: unknown) => void;
      const promise = new Promise<unknown>((done, fail) => {
        resolve = done;
        reject = fail;
      });
      return { promise, resolve, reject };
    })();
    const id = promptId ?? crypto.randomUUID();
    const queued: Queued = { id, text, attachments, at: Date.now(), resolve, reject, written };
    intent.queued = [...intent.queued, queued];
    if (bound && this.port) queued.ticket = { port: this.port, value: bound.catch(() => undefined) };
    // A prompt sent while the switch waits for the trust answer keeps this send's gesture for
    // after Trust (the first held prompt only: one ticket per send).
    // One with the ticket its Enter bound keeps that, and takes or holds no other.
    if (!queued.ticket && intent.phase === "trust" && intent.queued.length === 1) this.handlers.holdPrompt?.(id);
    // The first prompt held behind the start keeps this send's gesture as its ticket now: the
    // relay grants a prompt only on a gesture under 30 s old, and a harness can take longer to
    // start, so the prompt came back "Not sent. Press Retry" (#23031). Only the person's own send
    // (a seeded one keeps its host ticket or has no gesture to keep), not before a start on another
    // machine, which needs this gesture, and not when this send restarts the switch: its
    // session/new may need the gesture for its folder.
    else if (
      !queued.ticket &&
      byPerson &&
      !restarts &&
      // A start sent in this same turn takes the Enter itself (its folder check may need it) and
      // carries it to this prompt as its start credit.
      !intent.startedThisTurn &&
      intent.queued.length === 1 &&
      this.port &&
      (intent.sessionId || !this.port.startsOnSend?.())
    )
      queued.ticket = {
        port: this.port,
        value: this.takeTicket({ method: "session/prompt", params: { promptId: id } }),
      };
    if (!intent.shown) {
      // The pick waited for this prompt: the pane moves to the new chat now.
      intent.shown = true;
      this.port?.leave();
    }
    this.changed();
    if ((intent.sessionId || this.port?.startsOnSend?.()) && !intent.running) void this.run(intent);
    return promise;
  }

  /// A model pick. While a switch is pending it is recorded for the new session; in a live
  /// session it draws at once and goes to the agent, reverting if the agent refuses it. Resolves
  /// whether the pick holds: false when the agent refused it or there was no session to take it.
  pickModel(model: string, live?: { sessionId: string; model?: string }): Promise<boolean> {
    const intent = this.intent;
    if (intent) {
      intent.config = { ...intent.config, model };
      this.changed();
      return Promise.resolve(true);
    }
    const port = this.port;
    if (!port || !live) return Promise.resolve(false);
    const pick: NonNullable<SwitchView["model"]> = { sessionId: live.sessionId, from: live.model, model };
    this.modelPick = pick;
    // The person's own pick now is what the chip draws: no earlier held pick draws over it.
    this.settling = undefined;
    this.changed();
    return port.setModel(model).then(
      () => {
        if (this.modelPick === pick) {
          this.modelPick = { ...pick, answered: true };
          this.changed();
        }
        return true;
      },
      (error) => {
        if (this.modelPick !== pick) return false;
        this.modelPick = undefined;
        this.changed();
        this.handlers.notice?.(switchFailedText("model", model, error));
        return false;
      },
    );
  }
  /// A permission mode or config option picked while a switch is pending; false otherwise.
  /// A held pick takes a gesture ticket at once (pane-native transport); a live pick needs none.
  pickMode(mode: string): boolean {
    if (!this.intent) return false;
    this.intent.config = { ...this.intent.config, mode };
    this.intent.tickets.set("mode", this.takeTicket({ method: "session/set_mode", params: { modeId: mode } }));
    this.changed();
    return true;
  }
  pickConfig(configId: string, value: string, live?: { sessionId: string; current?: string; model?: string }): boolean {
    if (!this.intent) {
      const port = this.port;
      if (!port || !live) return false;
      // A second pick of the same option replaces the first; the model's and other options' stay.
      const earlier = this.configPicks.find((item) => item.configId === configId && item.sessionId === live.sessionId);
      // The model this pick is made on: the one a model pick in flight draws, else the session's.
      // Never an earlier pick's: the chat may run another model since.
      const modelAt = this.modelPick?.sessionId === live.sessionId ? this.modelPick.model : live.model;
      const pick: ConfigPick = {
        sessionId: live.sessionId,
        configId,
        from: earlier?.from ?? live.current,
        value,
        ...(modelAt !== undefined && { modelAt }),
      };
      const others = (list: readonly ConfigPick[]) => list.filter((item) => item.configId !== configId);
      this.configPicks = [...others(this.configPicks), pick];
      this.settling = undefined;
      this.changed();
      void port.setConfig(configId, value).then(
        () => {
          if (!this.configPicks.includes(pick)) return;
          this.configPicks = [...others(this.configPicks), { ...pick, answered: true }];
          this.changed();
        },
        (error) => {
          if (!this.configPicks.includes(pick)) return;
          this.configPicks = others(this.configPicks);
          this.changed();
          this.handlers.notice?.(switchFailedText("model", value, error));
        },
      );
      return true;
    }
    this.holdConfig(this.intent, configId, value);
    this.changed();
    return true;
  }

  /// Records a config pick on `intent` for its session, with the pick's gesture ticket.
  private holdConfig(intent: Intent, configId: string, value: string): void {
    intent.config = { ...intent.config, options: { ...intent.config.options, [configId]: value } };
    intent.tickets.set(
      `config:${configId}`,
      this.takeTicket({ method: "session/set_config_option", params: { configId, value } }),
    );
  }

  private takeTicket(intent: GestureIntent): Promise<string | undefined> {
    const gesture = this.handlers.gesture;
    if (!gesture) return Promise.resolve(undefined);
    try {
      return gesture(intent).catch(() => undefined);
    } catch {
      return Promise.resolve(undefined);
    }
  }

  /// Cancel on a queued prompt: it leaves the queue and goes back to the composer. The harness
  /// keeps starting.
  cancelQueued(id: string): void {
    const intent = this.intent;
    const prompt = intent?.queued.find((candidate) => candidate.id === id);
    if (!intent || !prompt) return;
    intent.queued = intent.queued.filter((candidate) => candidate !== prompt);
    this.handlers.restore?.(prompt.text, prompt.attachments);
    // Back in the composer (`handedBack`): the sender puts nothing back.
    prompt.reject(Object.assign(startCancelled(), { handedBack: true }));
    this.changed();
  }

  /// The composer's Stop while the shown chat's prompts wait for its agent to start: they all go
  /// back to the composer, in order, as Cancel on each did. The harness keeps starting. False when
  /// no prompt waits here (Stop stops the running turn then).
  cancelQueuedAll(): boolean {
    const intent = this.intent;
    if (!intent?.shown || intent.queued.length === 0) return false;
    const held = intent.queued;
    intent.queued = [];
    this.handBack(held);
    for (const prompt of held) prompt.reject(Object.assign(new Error(t("switch.cancelled")), { handedBack: true }));
    this.changed();
    return true;
  }

  /// After the folder's Trust answer: the switch that waited for it starts the same harness in the
  /// same folder now, and sends the prompts it kept, once (the trust route's re-run, direct.ts).
  resumeAfterTrust(): void {
    const intent = this.intent;
    if (intent?.phase !== "trust") return;
    intent.phase = "starting";
    this.changed();
    void this.run(intent);
  }

  /// Retry after a failure: starts the harness again (the prompt stays in the composer).
  retry(): void {
    const intent = this.intent;
    if (intent?.phase === "failed")
      void this.switchTo(intent.harness, this.restartFolder(intent), { deferred: !intent.shown });
  }

  /// The user went elsewhere (another session, a fork, a default new chat): the switch ends and
  /// its queued prompts go back to the composer.
  /// The New Tab page closed (cx-e2aa): a switch a pick started behind it, never shown because no
  /// prompt went, ends and its session is discarded. A shown switch is the chat's own.
  cancelDeferred(): void {
    if (this.intent && !this.intent.shown) this.cancel();
  }

  /// The local session a pick on a sessionless page started (a model row of another agent, such as
  /// GPT-6.1 Sol on a Claude page), once its start settled: undefined when no pick is held, it
  /// started none (failed, waits for Trust, a chat that starts on its first send) or `timeoutMs`
  /// passed first. A Cloud start from that page names it as the chat it replaces (`replacesChat`),
  /// so the host's hold on a start it saw open there (AcpmuxPaneReplacements) never refuses the
  /// Cloud start as "a chat is already starting in this tab" (cmux#45946).
  pickSession(timeoutMs: number): Promise<string | undefined> {
    const settled = (): { sessionId?: string } | undefined => {
      const intent = this.intent;
      if (!intent || intent.phase === "failed" || intent.phase === "trust") return {};
      if (intent.sessionId) return { sessionId: intent.sessionId };
      // Nothing is starting it: no client runs it now (a chat that starts on its first send, or no connection).
      if (!intent.running) return {};
      return undefined;
    };
    const now = settled();
    if (now) return Promise.resolve(now.sessionId);
    return new Promise((resolve) => {
      const deadline = this.clock.now() + timeoutMs;
      let cancelTimer: (() => void) | undefined;
      const finish = (sessionId: string | undefined) => {
        cancelTimer?.();
        unsubscribe();
        resolve(sessionId);
      };
      const check = () => {
        const done = settled();
        if (done) return finish(done.sessionId);
        if (this.clock.now() >= deadline) return finish(undefined);
        // A shown pick's session is set before its open answers, with no change to draw: look again.
        cancelTimer = this.clock.schedule(
          check,
          Math.min(PICK_SESSION_POLL_MS, Math.max(0, deadline - this.clock.now())),
        );
      };
      const unsubscribe = this.subscribe(() => {
        const done = settled();
        if (done) finish(done.sessionId);
      });
      check();
    });
  }

  cancel(): void {
    const intent = this.intent;
    if (intent) {
      this.intent = undefined;
      this.retire(intent, true);
    }
    this.modelPick = undefined;
    this.configPicks = [];
    this.settling = undefined;
    this.left = undefined;
    this.changed();
  }

  /// The highlight rests on `harness` in the picker (the pointer, the arrows, or the choices
  /// opening on it). Debounced; a repeat of the last hint within PREWARM_REPEAT_MS and the
  /// harness the pane already runs are not sent. The hint names the folder a switch would use.
  hint(harness: string | undefined): void {
    if (harness === this.hintTarget) return;
    this.cancelHintTimer();
    this.hintTarget = harness;
    // A connection that cannot prewarm (remote origin, no _acpmux/prewarm) starts no timer.
    if (!harness || !this.port?.prewarmSupported()) return;
    this.cancelHint = this.clock.schedule(() => {
      this.cancelHint = undefined;
      const port = this.port;
      if (!port || this.hintTarget !== harness) return;
      const shown = port.shown();
      const running = this.intent?.harness ?? shown?.harness;
      if (harness === running) return;
      const now = this.clock.now();
      const last = this.lastHint;
      if (last?.harness === harness && now - last.at < PREWARM_REPEAT_MS) return;
      this.lastHint = { harness, at: now };
      port.prewarm(harness, this.intent?.cwd ?? shown?.cwd);
    }, PREWARM_DEBOUNCE_MS);
  }

  private cancelHintTimer(): void {
    this.cancelHint?.();
    this.cancelHint = undefined;
  }

  /// Ends `intent`: discards the session it started that nobody opened, settles what waits on it.
  private retire(intent: Intent, restoreQueued: boolean): void {
    if (intent.sessionId && !intent.reused && intent.phase !== "failed") this.port?.discard(intent.sessionId);
    intent.sessionId = undefined;
    if (restoreQueued && intent.queued.length) {
      this.handBack(intent.queued);
      for (const prompt of intent.queued) prompt.reject(Object.assign(startCancelled(), { handedBack: true }));
      intent.queued = [];
    }
    intent.done.resolve(undefined);
  }

  /// A step answered on a client the switch no longer runs on (its connection dropped, or a
  /// reconnect replaced it): the client connected now, if any, runs the start again; with none yet,
  /// `connect` runs it when one comes. A reconnect that came while the old step was out found the
  /// intent still running and left it to that step.
  private runOnNextClient(intent: Intent): void {
    if (this.port && !intent.running && intent.phase !== "failed" && intent.phase !== "trust") void this.run(intent);
  }

  /// A start whose connection to acpmux was lost before the pane replaced it: no failure and no
  /// card. The prompts stay held and the switch stays starting; a reconnect runs it on the next
  /// client (`connect`), and until one comes it asks this client again, 1 s, 2 s, ... up to 15 s
  /// apart, for as long as this switch is the current one.
  private retryAfterLoss(intent: Intent, port: SwitchPort, error: unknown): void {
    // The app's log still says what failed, as a failed start's does (#44964).
    logStartFailure(intent.harness, intent.sessionId, startFailureCause(error));
    const delay = Math.min((intent.lossRetry?.delay ?? 500) * 2, 15_000);
    if (intent.lossRetry) clearTimeout(intent.lossRetry.timer);
    const timer = setTimeout(() => {
      if (this.intent === intent && this.port === port) this.runOnNextClient(intent);
    }, delay);
    intent.lossRetry = { timer, delay };
  }

  private async run(intent: Intent): Promise<void> {
    const port = this.port;
    if (!port || intent.running) return;
    if (intent.lossRetry) clearTimeout(intent.lossRetry.timer);
    let sessionId = intent.sessionId;
    // A chat on another machine starts with the first send, never with a pick (cx-k21v).
    if (!sessionId && intent.queued.length === 0 && port.startsOnSend?.()) return;
    intent.running = port;
    if (!sessionId) {
      // A start that never answers fails into the switch's card, with Retry and the held prompts
      // back in the composer, instead of holding them under a Thinking line forever (cmux#55755).
      let expired = false;
      const stopDeadline = this.clock.schedule(() => {
        if (this.intent !== intent || intent.running !== port || intent.phase !== "starting") return;
        expired = true;
        intent.running = undefined;
        this.fail(intent, new Error(t("switch.startTimedOut", { agent: agentName(intent.harness) })));
      }, START_DEADLINE_MS);
      try {
        sessionId = await port.create(intent.harness, intent.cwd, intent.config.model);
      } catch (error) {
        stopDeadline();
        if (expired) return;
        if (intent.running === port) intent.running = undefined;
        // A dropped connection is not a failure: the next client runs it again.
        if (this.intent !== intent) return;
        if (this.port !== port) return this.runOnNextClient(intent);
        if (isConnectionLoss(error)) return this.retryAfterLoss(intent, port, error);
        this.fail(intent, error);
        return;
      }
      stopDeadline();
      // Answered after the deadline failed it, or after a newer pick: nobody uses that session.
      if (expired || this.intent !== intent) {
        if (sessionId) port.discard(sessionId);
        return;
      }
      if (!sessionId) {
        if (intent.running === port) intent.running = undefined;
        // A client whose connection dropped or was replaced while `session/new` was out answers no
        // session (direct.ts startSession on a closed client): no failure either, the next client
        // runs the start again. Failing here showed "cmux did not start a session" on a new chat
        // whose session acpmux had started (Leo, 2026-11-17: "i also ran into this error jsut now
        // when starting a chat!").
        if (this.port !== port) return this.runOnNextClient(intent);
        this.fail(intent, new Error(t("switch.noSession")));
        return;
      }
      intent.sessionId = sessionId;
    }
    if (!intent.shown) {
      intent.running = undefined;
      intent.phase = "waiting";
      this.changed();
      return;
    }
    let opened: string | undefined;
    try {
      opened = await port.open(sessionId);
    } catch (error) {
      if (intent.running === port) intent.running = undefined;
      if (this.intent !== intent) return;
      if (this.port !== port) return this.runOnNextClient(intent);
      if (isConnectionLoss(error)) return this.retryAfterLoss(intent, port, error);
      this.fail(intent, error);
      return;
    }
    if (this.intent !== intent) return;
    // A newer open of this same chat won (its store sub fell and opened it again, issue 44964): with
    // the chat on screen and attached, the start is opened, not "cmux did not start a session".
    if (!opened && this.port === port && port.shown()?.sessionId === sessionId) {
      const attached = await port.attached?.(sessionId).catch(() => false);
      if (this.intent !== intent) return;
      if (attached && port.shown()?.sessionId === sessionId) opened = sessionId;
    }
    if (!opened) {
      if (intent.running === port) intent.running = undefined;
      if (this.port !== port) return this.runOnNextClient(intent);
      this.fail(intent, new Error(t("switch.noSession")));
      return;
    }
    this.left = undefined;
    this.handlers.opened?.(opened);
    // What was picked while acpmux started the harness. A pick the opened session already has is
    // not sent: the first prompt waits on every pick, and each is a round trip to the agent, seconds
    // apiece on a busy Mac (Leo, 2026-11-05, on a new chat: "it thinks so so long..."). The model
    // goes first and the rest after it, together: a model switch resets an effort or Fast tier the
    // new model lacks (cmux-codex-acp `set_option`), so an effort sent beside it could land first
    // and be reset, and the chat ran on the model's default level, not the one picked (Leo
    // 2026-11-17: picks "don't randomly change to other things").
    const { model, mode, options } = intent.config;
    const live = port.shown();
    const switchesModel = model !== undefined && model !== live?.model;
    // What the agent answered for, drawn over the session's reports until they name it (`Settling`).
    const settled: { model?: Settling["model"]; mode?: Settling["mode"]; options: Settling["options"][number][] } = {
      options: [],
    };
    if (model && switchesModel)
      await port.setModel(model).then(
        () => {
          settled.model = { ...(live?.model !== undefined && { from: live.model }), value: model };
        },
        (error) => this.refused(model, error),
      );
    if (this.intent !== intent) return;
    const applied: Promise<void>[] = [];
    // A pick the host refuses (a transport refusal) says so; any other refusal stays quiet, as before.
    const pickRefused = (error: unknown) => {
      if (isHostRefusal(error)) this.handlers.notice?.(errorMessage(error));
    };
    const ticket = (key: string) => intent.tickets.get(key) ?? Promise.resolve(undefined);
    // A pick held before the session named its options (a New Tab combo's effort or Fast) goes under
    // the opened session's own option id and value; one it offers no option or no such value for is
    // not sent, and a session that reports an empty list takes none. A session whose attach carried
    // no list at all (an older acpmux, a port that cannot read it) has said nothing to resolve the
    // picks against: they go as they were held, as before, and the agent answers for them. After a
    // model switch the levels the session listed were the old model's: an effort goes under the
    // session's effort option whatever it listed, as the composer offered it for the picked model.
    const offered = live?.configOptions;
    // A held mode the agent refuses always says so: a company-managed Mac's Claude Code settings can
    // disable a mode, and the chat would otherwise run on another one with no reason given.
    if (mode && mode !== live?.modeId)
      applied.push(
        ticket("mode")
          .then((t) => port.setMode(mode, t))
          .then(
            () => {
              settled.mode = { ...(live?.modeId !== undefined && { from: live.modeId }), value: mode };
            },
            (error) => this.handlers.notice?.(switchFailedText("mode", mode, error)),
          ),
      );
    for (const [configId, value] of Object.entries(options)) {
      const pick = offered
        ? heldOptionPick(configId, value, offered, { anyEffortLevel: switchesModel })
        : { configId, value };
      if (!pick) continue;
      const current = offered?.find((option) => option.id === pick.configId)?.currentValue ?? undefined;
      if (!switchesModel && current === pick.value) continue;
      // The ticket is bound to this config pick. `heldOptionPick` may rename an effort or Fast
      // option to the id the opened harness reports; the native relay accepts those aliases.
      applied.push(
        ticket(`config:${configId}`)
          .then((t) => port.setConfig(pick.configId, pick.value, t))
          .then(() => {
            settled.options.push({
              configId: pick.configId,
              ...(current !== undefined && { from: current }),
              value: pick.value,
            });
          }, pickRefused),
      );
    }
    // Prompts go out after the picks, so the first turn runs on what the user chose.
    await Promise.all(applied);
    if (this.intent !== intent) return;
    if (settled.model || settled.mode || settled.options.length) this.settling = { sessionId: opened, ...settled };
    // A ticket taken on an earlier connection cannot cross the reconnect boundary. Sending the
    // prompt without it would recreate the issue's failed bubble, so return it to the composer and
    // make the next Enter start a fresh switch with a new gesture.
    if (intent.queued.some((prompt) => prompt.ticket && prompt.ticket.port !== port)) {
      this.handBack(intent.queued);
      for (const prompt of intent.queued) prompt.reject(Object.assign(startCancelled(), { handedBack: true }));
      intent.queued = [];
      intent.running = undefined;
      intent.phase = "failed";
      intent.error = t("switch.unknownError");
      this.changed();
      intent.done.resolve(undefined);
      return;
    }
    // Each prompt goes with its own ticket: the first one's send took (#23031), or the one the
    // composer bound at the Enter of a send it held for its files. One without a ticket falls back
    // to the port's normal live-gesture path.
    // A prompt that joins while they resolve gets its own collected too, before any goes.
    const tickets = new Map<Queued, string | undefined>();
    for (;;) {
      const missing = intent.queued.filter((prompt) => !tickets.has(prompt));
      if (!missing.length) break;
      await Promise.all(
        missing.map(async (prompt) => {
          tickets.set(prompt, prompt.ticket?.port === port ? await prompt.ticket.value : undefined);
        }),
      );
      if (this.intent !== intent || this.port !== port) return;
    }
    const queued = intent.queued;
    intent.queued = [];
    this.intent = undefined;
    for (const prompt of queued) {
      port.send(prompt.text, prompt.attachments, prompt.id, tickets.get(prompt)).then((value) => {
        prompt.written?.();
        prompt.resolve(value);
      }, prompt.reject);
    }
    this.changed();
    intent.done.resolve(opened);
  }

  /// Prompts the composer gets back, with their attachments; nothing is lost.
  private handBack(prompts: Queued[]): void {
    this.handlers.restore?.(
      prompts.map((prompt) => prompt.text).join("\n\n"),
      prompts.flatMap((prompt) => prompt.attachments),
    );
  }

  private refused(model: string, error: unknown): void {
    this.handlers.notice?.(switchFailedText("model", model, error));
  }

  private fail(intent: Intent, error: unknown): void {
    // Trust is a separate binary decision in the pane: the one trust question owns the next step,
    // never a generic "Couldn't start" card with Retry. The switch keeps its harness, folder and
    // prompts and waits; Trust runs it again (`resumeAfterTrust`) and sends them once (cx-nn3e).
    if (isTrustRefusal(error)) {
      intent.phase = "trust";
      intent.error = undefined;
      intent.code = undefined;
      intent.signInExpired = undefined;
      intent.cause = undefined;
      // The Trust click's gesture goes to the answer; the prompt keeps its own send's gesture.
      const first = intent.queued[0];
      if (first && !first.ticket) this.handlers.holdPrompt?.(first.id);
      this.changed();
      return;
    }
    intent.phase = "failed";
    // acpmux's spawn error says only the io error ("No such file or directory"), the same for a
    // missing CLI and a gone folder; its `recovery` says which ("claude-agent-acp is not installed",
    // "The folder … is gone"), so the card reads both: a missing agent gets Install, not a dead end.
    const typed = error as { errorKind?: unknown; recovery?: unknown } | undefined;
    const recovery =
      typed?.errorKind === "spawn.failed" && typeof typed.recovery === "string" ? typed.recovery : undefined;
    intent.error = [startErrorMessage(error) || t("switch.unknownError"), recovery].filter(Boolean).join("\n");
    intent.code = startFailureCode(error);
    // What actually failed stays under Details and goes to the app's log with the chat it was
    // starting, so a start that fails for every agent at once can be told apart (#44964).
    intent.cause = startFailureCause(error);
    logStartFailure(intent.harness, intent.sessionId, intent.cause);
    // An agent that is not signed in: cmux-tui codes it for another machine; acpmux on this Mac
    // names it in `data.reason` only. Either is the one sign-in code the card reads (hq#11225).
    const signIn = error as { reason?: unknown; errorKind?: unknown } | undefined;
    if (intent.code === SIGN_IN_REQUIRED || signIn?.reason === SIGN_IN_REASON) {
      intent.code = SIGN_IN_REQUIRED;
      intent.signInExpired = signIn?.errorKind === "auth.expired" ? true : undefined;
    } else intent.signInExpired = undefined;
    // A missing agent or an unserved model route: cmux-tui codes them for another machine; acpmux
    // on this Mac says them in `data.reason` only. Either reads as the one code (hq#11225).
    if (!intent.code && typeof signIn?.reason === "string") {
      if (signIn.reason === NOT_INSTALLED_REASON) intent.code = HARNESS_MISSING;
      else if (ROUTE_REASONS.has(signIn.reason)) intent.code = ROUTE_UNAVAILABLE;
    }
    if (intent.queued.length) {
      this.handBack(intent.queued);
      // The prompts are back in the composer (`handedBack`); acpmux's refusal reason rides along.
      const refusal = error as { reason?: unknown } | undefined;
      const reason = Object.assign(new Error(intent.error), {
        handedBack: true,
        ...(typeof refusal?.reason === "string" ? { reason: refusal.reason } : {}),
        // What actually failed, for a caller's own card (New Tab's): startFailureCause reads it back.
        ...(intent.cause ? { startCause: intent.cause } : {}),
        // Its code, apart from `code` (a handed-back prompt's own failure reads `code`): the caller's
        // card reads it back through startFailureCode, so New Tab words the start as this card does.
        ...(intent.code ? { startCode: intent.code } : {}),
      });
      for (const prompt of intent.queued) prompt.reject(reason);
      intent.queued = [];
    }
    this.changed();
    intent.done.resolve(undefined);
  }

  /// Where a start that ended starts again (Retry, a send after its failure, the next pick that
  /// names no folder): its own folder, unless the pane refused that one (`transport.path_outside_roots`).
  /// Then the pane's start folder as it is now, or `null` (no folder, the host fills it), never the
  /// refused folder again, which could only fail the same way (cmux#40938).
  private restartFolder(intent: Intent): string | null | undefined {
    if (!refusedFolder(intent)) return intent.cwd;
    const start = this.port?.startFolder?.();
    return start && start !== intent.cwd ? start : null;
  }

  private changed(): void {
    const intent = this.intent;
    this.current = {
      ...(intent && {
        intent: {
          id: intent.id,
          harness: intent.harness,
          phase: intent.phase,
          shown: intent.shown,
          sessionId: intent.sessionId,
          error: intent.error,
          code: intent.code,
          ...(intent.signInExpired && { signInExpired: true as const }),
          ...(intent.cause && { cause: intent.cause }),
          queued: intent.queued.map(({ id, text, attachments, at }) => ({ id, text, attachments, at })),
          config: intent.config,
          cwd: intent.cwd,
        },
      }),
      ...(this.modelPick && { model: this.modelPick }),
      ...(this.configPicks.length > 0 && { configs: this.configPicks }),
      ...(this.settling && { settling: this.settling }),
    };
    for (const listener of this.listeners) listener();
  }
}

/// The snapshot as the pane draws it under `view`. Without a switch it is `raw` (or `raw` with a
/// picked model drawn until the session reports a change). During one, the target harness's
/// composer comes from the session once it attaches, else from what that harness last reported
/// (harnessProfiles.ts), else from the catalog; queued prompts draw as the user's messages.
/// The model a new chat on `harness` in `folder` starts on before anything is picked: acpmux's
/// saved default or the profile's own model (`start`, acpmux start_defaults.rs), else the one last
/// picked on it here (lastPick.ts) while the harness still offers it, else acpmux's catalog
/// default, else what a session acpmux last started there reported, else its last session's, else
/// the catalog's first. For New Tab (`newTab`), acpmux's New Tab start (`start.newTab`) stands in
/// for `start`: a pick in a chat saves acpmux's default, and New Tab is no chat (Leo 2026-11-27:
/// "it should purely just be new tab"). Its last pick here is then New Tab's own (ComposerPickers).
export function defaultModel(
  harness: string,
  catalog: Catalog,
  profiles: HarnessProfiles = harnessProfiles,
  folder?: string,
  newTab = false,
): string | undefined {
  const profile = profiles.get(harness);
  const started = catalog.find((entry) => entry.id === harness)?.start;
  const start = newTab && started?.newTab ? started.newTab : started;
  // A saved default (acpmux defaults, or a pick acpmux saved) or the profile's own model wins over
  // this page's last pick: acpmux starts the chat on it.
  const decided = start?.modelSource === "saved" || start?.modelSource === "profile" ? start.model : undefined;
  return (
    decided ??
    lastOfferedModel(harness, catalog, folder) ??
    start?.model ??
    profile?.startModel ??
    profile?.model ??
    catalog.find((entry) => entry.id === harness)?.models[0]?.id
  );
}

/// The model last picked on `harness` in `folder` (lastPick.ts), while the harness still offers it.
export function lastOfferedModel(harness: string, catalog: Catalog, folder?: string): string | undefined {
  const picked = lastModel(harness, folder);
  const models = catalog.find((entry) => entry.id === harness)?.models ?? [];
  return picked && (models.length === 0 || models.some((model) => model.id === picked)) ? picked : undefined;
}

/// `raw` with each of a finished switch's picks drawn over the value it replaced while the session
/// still reports that value (`Settling`).
function withSettling(raw: AcpmuxSnapshot, settling: Settling | undefined): AcpmuxSnapshot {
  const summary = raw.summary;
  if (!settling || !summary || summary.sessionId !== settling.sessionId) return raw;
  const replaces = (pick: { from?: string; value: string } | undefined, reported: string | undefined) =>
    pick !== undefined && reported === pick.from && reported !== pick.value;
  let next = summary;
  if (replaces(settling.model, summary.model))
    next = { ...next, model: settling.model!.value, confirmedModel: summary.model };
  if (summary.modes && replaces(settling.mode, summary.modes.currentModeId))
    next = { ...next, modes: { ...summary.modes, currentModeId: settling.mode!.value } };
  if (summary.configOptions && settling.options.length) {
    const configOptions = summary.configOptions.map((option) => {
      const pick = settling.options.find((candidate) => candidate.configId === option.id);
      return pick && replaces(pick, option.currentValue) ? { ...option, currentValue: pick.value } : option;
    });
    if (configOptions.some((option, at) => option !== summary.configOptions![at])) next = { ...next, configOptions };
  }
  return next === summary ? raw : { ...raw, summary: next };
}

export function applySwitch(
  raw: AcpmuxSnapshot,
  view: SwitchView,
  catalog: Catalog = raw.catalog,
  profiles: HarnessProfiles = harnessProfiles,
): AcpmuxSnapshot {
  const intent = view.intent;
  if (!intent) {
    const base = withSettling(raw, view.settling);
    const pick = view.model;
    let summary = base.summary;
    if (!summary) return base;
    // The model pick and each option pick draw together: none hides another still in flight.
    if (
      pick &&
      summary.sessionId === pick.sessionId &&
      summary.model !== pick.model &&
      (summary.model === pick.from || !pick.answered)
    )
      summary = { ...summary, model: pick.model, confirmedModel: summary.model };
    for (const config of view.configs ?? []) {
      if (summary.sessionId !== config.sessionId) continue;
      const option = summary.configOptions?.find((item) => item.id === config.configId);
      if (!option || option.currentValue === config.value) continue;
      // Answered, and the session reports another value than the pick left: it is the session's.
      if (config.answered && option.currentValue !== config.from) continue;
      // Answered, and the session runs another model since: its reset level is the session's.
      if (modelMoved(config, summary.confirmedModel ?? summary.model)) continue;
      summary = {
        ...summary,
        configOptions: summary.configOptions?.map((item) =>
          item.id === config.configId ? { ...item, currentValue: config.value } : item,
        ),
      };
    }
    return summary === base.summary ? base : { ...base, summary };
  }
  const name = agentName(intent.harness, catalog.find((entry) => entry.id === intent.harness)?.name);
  const attached = intent.shown && intent.sessionId !== undefined && raw.sessionId === intent.sessionId;
  const live = attached ? raw.summary : undefined;
  const profile = profiles.get(intent.harness);
  const config = intent.config;
  const predicted = config.model ?? live?.model ?? defaultModel(intent.harness, catalog, profiles, intent.cwd);
  // Before the session reports, the mode acpmux answers it will start the chat in
  // (`_acpmux/start_mode`, kept per harness and folder), never the mode the harness's last chat
  // ran, nor another folder's answer; none without an answer for this folder.
  const modes =
    live?.modes ??
    (profile?.modes && {
      ...profile.modes,
      currentModeId:
        raw.origin === "remote" || raw.origin === "peer"
          ? undefined
          : exactStartMode(intent.harness, intent.cwd)?.modeId,
    });
  const entry = catalog.find((candidate) => candidate.id === intent.harness);
  // A held mode with no modes to name it among (the harness's first chat on this page, its session
  // not attached yet) is named from the harness family's own menu, so the access chip keeps the
  // pick from the New Tab into the chat's first frames instead of the inert "Mode" chip.
  const familyMenu = !modes && config.mode ? harnessFamilyMenu(entry?.family, intent.harness) : undefined;
  const heldModes = familyMenu && {
    availableModes: familyMenu.rows.map(({ id, name, description }) => ({ id, name, description })),
  };
  const reported = live?.configOptions ?? profile?.configOptions;
  // A held effort with no effort option to draw it on (as for the mode) is drawn on one made from
  // the picked model's catalog levels, so the chip keeps the level picked, not acpmux's start level.
  const heldEffort = Object.entries(config.options).find(([id]) => isEffortOption({ id }));
  const levels = entry?.models.find((choice) => choice.id === predicted)?.efforts ?? [];
  const configOptions =
    heldEffort && levels.length > 1 && !reported?.some(isEffortOption)
      ? [
          ...(reported ?? []),
          {
            id: heldEffort[0],
            category: "thought_level",
            currentValue: heldEffort[1],
            options: levels.map((value) => ({ value })),
          },
        ]
      : reported;
  const held = { ...config.options };
  for (const [configId, value] of Object.entries(config.options)) {
    // The levels a session lists are its model's; a held effort is one the composer offered for the
    // picked model.
    const pick = heldOptionPick(configId, value, configOptions ?? [], { anyEffortLevel: true });
    if (pick && !(pick.configId in held)) held[pick.configId] = pick.value;
  }
  const shownModes = modes ?? heldModes;
  const summary: Summary = {
    ...(live ?? { sessionId: "", turnCount: 0, cwd: raw.summary?.cwd ?? intent.cwd }),
    harness: intent.harness,
    model: predicted,
    // Nothing to confirm before a session: the composer sequences picks against what it draws.
    confirmedModel: live ? live.model : predicted,
    modes: shownModes && config.mode ? { ...shownModes, currentModeId: config.mode } : shownModes,
    configOptions: configOptions?.map((option) =>
      option.id in held ? { ...option, currentValue: held[option.id] } : option,
    ),
    promptCapabilities: live?.promptCapabilities ?? profile?.promptCapabilities,
  };
  const switching: NonNullable<AcpmuxSnapshot["switching"]> = {
    harness: intent.harness,
    name,
    phase: intent.phase === "failed" ? "failed" : intent.shown ? "starting" : "deferred",
    ...(intent.error && { error: intent.error }),
    ...(intent.code && { code: intent.code }),
    ...(intent.signInExpired && { signInExpired: true as const }),
    ...(intent.cause && { cause: intent.cause }),
  };
  // A held prompt reads as sent: no start status on it (the Thinking line under it covers the
  // start, conversation/turns.ts), and its footer keeps the room the sent prompt's has. It draws
  // what its send's row and acpmux's echo draw (direct/queue.ts `sentRowContent`): its pastes and
  // images with its words from the Enter, never its words alone with the rest popping in once the
  // agent is up (#66280).
  const queued: AcpmuxRow[] = intent.queued.map((prompt) => ({
    id: `local-${prompt.id}`,
    // The sent prompt keeps this id as version 1, so its row draws again once it went.
    version: 0,
    at: prompt.at,
    kind: "user",
    ...sentRowContent(prompt.text, [...prompt.attachments]),
    pending: true,
    queued: prompt.id,
  }));
  if (!intent.shown || attached)
    return { ...raw, summary, switching, rows: queued.length ? [...raw.rows, ...queued] : raw.rows };
  return {
    ...raw,
    rows: queued,
    sessionId: undefined,
    summary,
    switching,
    isWorking: false,
    queue: [],
    permission: undefined,
    permissionGroups: raw.permissionGroups && { ...raw.permissionGroups, groups: [] },
    canLoadOlder: false,
    canFork: false,
    canHandoff: false,
    handoff: undefined,
    commands: [],
    missingSession: undefined,
    unavailable: undefined,
    missingReason: undefined,
  };
}

/// The pane's relay refused the intent's folder (AcpmuxPathPolicy): it is outside the pane's roots.
function refusedFolder(intent: { phase: string; code?: string; cwd?: string }): boolean {
  return intent.phase === "failed" && intent.code === "transport.path_outside_roots" && !!intent.cwd;
}
