import {
  isHostRefusal,
  startCancelled,
  switchFailedText,
  startErrorMessage,
  optionFailedText,
} from "./transportErrors";
import { logStartFailure, startFailureCause, startFailureCode, isConnectionLoss } from "./startFailure";
import type { ComposerAttachment } from "./attachments";
import { agentName } from "./agents";
import { isDefaultChoice } from "./defaultChoice";
import { harnessProfiles, type HarnessProfiles } from "./harnessProfiles";
import { lastModel } from "./lastPick";
import { harnessModeRows } from "./harnessAccess";
import { heldOptionPick, isEffortOption, isFastModeOption, ULTRACODE } from "./heldOptions";
import { isTrustRefusal } from "./trustRefusal";
// Outside render: the store reads the pane language when building a string.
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
import { primeSentImages } from "./conversation/imageEntries";
import { sentRowContent } from "./direct/queue";
import type { RuleChange, RuleOutcome, RulePick } from "./pickRule";

// A harness or model switch as an intent. The pick changes picker, composer and session header in
// the same frame: the store records it, the pane draws the snapshot via `applySwitch`, and acpmux
// (adapter start/reuse, session/new, attach, then model, mode, options) runs behind it. Prompts sent
// before the session is ready queue on the intent, drawn as the user's message with the Thinking
// line already running (no start status, Leo 2026-11-01), and go out in order once ready; Stop hands
// them back to the composer. A newer pick replaces an older one (discarding any session acpmux
// started); a failure hands prompts back, marks the harness in the picker, and offers Retry. While a
// turn streams, a harness pick applies to the next turn: the next prompt opens the new chat. The
// store outlives a connection, so a reconnect resumes the switch on the new client.
//
// TODO(intents): port onto the IntentStore (webviews/src/protocol/intents, hq48-zero-latency,
// plans/cmux-next/zero-latency.md) once it lands on feat-cmux-next. One resource, "session", so its
// FIFO orders the switch before prompts and picks made during it. Kinds: `harness.switch` (op: leave,
// session/new, attach; supersede with abortSuperseded discarding the started session), `prompt.send`
// (op resolves once session/prompt is written, not at turn end; onPriorRefused "cancel" hands text
// and attachments back), `model.set`, `mode.set`, `config.set` (base from the session summary via
// resync on each client snapshot; confirm "event" retired by `receive` when the summary reports the
// value, since acpmux echoes no opid). The client is the IntentSender; link loss maps to
// ProtocolErrorCode.closed so setSender resends on reconnect. Stays outside the store: the deferred
// phase during a streaming turn, reuse of the empty chat just left, and the prewarm hint.

type Catalog = AcpmuxSnapshot["catalog"];
type Summary = NonNullable<AcpmuxSnapshot["summary"]>;

/// What the store needs from the connected acpmux client (direct.ts implements it).
export type SwitchPort = {
  /// A turn is running in the session the pane shows.
  turnRunning(): boolean;
  /// The shown session: id, harness, whether empty, its folder if a new chat can start there, its mode
  /// and config options (once attached).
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
          options?: readonly { value: string; name?: string | null }[];
        }[];
      }
    | undefined;
  /// `session/new` on `harness`; does not show it. `noProject`: in no project at all (the host's private
  /// agent-home folder), never the workspace's folder a start with no `cwd` is otherwise given.
  create(harness: string, cwd?: string, model?: string, noProject?: boolean): Promise<string | undefined>;
  /// Stops showing the current session (the pane draws the new chat meanwhile).
  leave(): void;
  open(sessionId: string): Promise<string | undefined>;
  /// Whether `sessionId` is on screen and attached (direct.ts `shownAndAttached`): an open that
  /// answered undefined although a newer open attached it is opened.
  attached?(sessionId: string): Promise<boolean>;
  /// Sends a prompt to the shown session, its optimistic row keyed by `promptId`. `ticket`: the
  /// gesture ticket taken while the switch held the send (`transport.gesture`).
  send(text: string, attachments: ComposerAttachment[], promptId: string, ticket?: string): Promise<unknown>;
  setModel(modelId: string): Promise<void>;
  /// `ticket`: the single-use gesture ticket the pick took (transport.gesture).
  setMode(modeId: string, ticket?: string): Promise<void>;
  setConfig(configId: string, value: string, ticket?: string): Promise<void>;
  /// Ends a session a superseded switch started and nobody used.
  discard(sessionId: string): void;
  /// Hints acpmux that a harness is likely next in `cwd`, so its pool can ready a session. No-op
  /// without support or on a remote-origin connection; never awaited.
  prewarm(harness: string, cwd?: string): void;
  /// The connection can take a prewarm hint (acpmux lists the method and calls it local).
  prewarmSupported(): boolean;
  /// The folder a new chat starts in now (startFolderModel.ts), undefined for none: where a start
  /// the pane refused the folder of starts again.
  startFolder?(): string | undefined;
  /// A chat on another machine starts only with its first send (cx-k21v): an earlier pick is
  /// remembered, and the send starts the session.
  startsOnSend?(): boolean;
  /// acpmux's picker rule (`_acpmux/pick/next`, acpmux pick_rule.rs): the next pick, whole, for one
  /// change. A harness picked without a model starts on the model it answers (another account of the
  /// same family keeps the model that account offers), never one this store guesses. Undefined: an
  /// acpmux that predates it, and the start keeps acpmux's own start model.
  nextPick?(current: RulePick, change: RuleChange): Promise<RuleOutcome | undefined>;
};

/// Injected time: the debounce is testable and the store keeps no timer while idle.
export type SwitchClock = { now(): number; schedule(run: () => void, ms: number): () => void };
export const browserSwitchClock: SwitchClock = {
  now: () => (typeof performance === "undefined" ? Date.now() : performance.now()),
  schedule: (run, ms) => {
    const timer = setTimeout(run, ms);
    return () => clearTimeout(timer);
  },
};

/// How long `session/new` may take before the start fails with Retry. acpmux bounds a start by its
/// budget (90 s default); past this the person sees why nothing happens (cmux#55755).
export const START_DEADLINE_MS = 120_000;

/// How long the pointer or keyboard rests on a harness before the prewarm hint goes out.
export const PREWARM_DEBOUNCE_MS = 150;
/// Re-hinting the same harness within this window is skipped (acpmux keeps only the newest hint,
/// so a different harness always goes out).
export const PREWARM_REPEAT_MS = 30_000;
/// How often `pickSession` rechecks a start that drew no change.
export const PICK_SESSION_POLL_MS = 50;

export type SwitchConfig = { model?: string; mode?: string; options: Readonly<Record<string, string>> };
/// A prompt the switch holds until its session takes it: text and attachments (paste chip, image),
/// drawn in its row from the send on.
export type QueuedSwitchPrompt = { id: string; text: string; attachments: readonly ComposerAttachment[]; at: number };

/// The switch as the pane draws it. A new object on every change (useSyncExternalStore).
export type SwitchView = {
  intent?: {
    id: number;
    harness: string;
    /// Starting: acpmux has not started the session. Waiting: it has; the pane waits for the next prompt
    /// (a turn was streaming at the pick). Failed: could not start. Trust: acpmux awaits the folder's
    /// trust answer; prompts are kept until then.
    phase: "starting" | "waiting" | "failed" | "trust";
    /// The pane draws the new chat (false while the old session's turn still streams).
    shown: boolean;
    sessionId?: string;
    error?: string;
    /// The refusal's code (`agent_session.team_vm_blocked`, ...): the failed card's way out.
    code?: string;
    /// A sign-in refusal (`agent_session.sign_in_required`) for an expired sign-in, not one never made.
    signInExpired?: true;
    /// What failed, in one line (startFailure.ts `startFailureCause`): the card's Details.
    cause?: string;
    queued: readonly QueuedSwitchPrompt[];
    config: SwitchConfig;
    cwd?: string;
    /// Why acpmux's pick is not exactly what was asked for (pick_rule.rs): the picker says it.
    pickReason?: string;
  };
  /// A model picked in a live session, drawn until the session reports a change. `answered`: the
  /// agent answered. Until then the pick draws over any reported model, an earlier pick's included.
  /// After, it draws only while the session still reports `from`, so a model reported under another
  /// id never stays masked.
  model?: { sessionId: string; from?: string; model: string; answered?: boolean };
  /// A config option picked in a live session, drawn until the session reports the value. `answered`
  /// as for `model`: afterwards it draws only while the session reports `from`, so a value set
  /// elsewhere shows as is.
  config?: { sessionId: string; configId: string; from?: string; value: string; answered?: boolean };
  /// Held picks a new chat's switch set as it ended (`run`), each drawn while the session still
  /// reports its prior value.
  settling?: Settling;
};

/// What a switch's held picks set on the session it opened, each answered by the agent: model, mode
/// and config options, with the value reported before (`from`). The switch ends as soon as the agent
/// answers, often before the session reports the new values; meanwhile each draws over the value it
/// replaced, so a chip goes from the held pick straight to the report, never back to the start value
/// (Leo 2026-11-17: picks "don't randomly change to other things"). Each draws only while the
/// session reports `from`.
export type Settling = {
  sessionId: string;
  model?: { from?: string; value: string };
  mode?: { from?: string; value: string };
  options: readonly { configId: string; from?: string; value: string }[];
  /// Prompts handed off to `port.send` at switch end, kept in `rows` under their `local-<id>` row id
  /// until `raw` draws or queues them so the transcript never flashes blank in between.
  prompts?: readonly QueuedSwitchPrompt[];
};

type Queued = QueuedSwitchPrompt & {
  attachments: ComposerAttachment[];
  /// The port acknowledged the prompt (a Quick Composer may close once it is).
  written?(): void;
  /// The send's gesture kept as a ticket on the port it was taken on: a harness can start slower than
  /// the gesture lives (#23031).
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
  /// Options of the harness itself the chat never lists (Cloud v2's start options, cloudV2Moves.ts
  /// `START_OPTIONS`): sent to the opened chat as given, before the first prompt.
  direct?: [string, string][];
  /// The change acpmux's picker rule answers before the start goes out (`SwitchPort.nextPick`).
  ruled?: { current: RulePick; change: RuleChange };
  pickReason?: string;
  /// The chat works in no project (`SwitchPort.create` `noProject`).
  noProject?: boolean;
  /// Each held mode or config pick's gesture ticket (`mode`, `config:<id>`), the newest pick's.
  tickets: Map<string, Promise<string | undefined>>;
  /// The port a run is in flight on; a reconnect runs again on the new one.
  running?: SwitchPort;
  /// A start again after connection loss on a port no reconnect has replaced yet (`retryAfterLoss`);
  /// cleared by any new run.
  lossRetry?: { timer: ReturnType<typeof setTimeout>; delay: number };
  done: { resolve(sessionId: string | undefined): void; promise: Promise<string | undefined> };
  /// The switch started in this event-loop turn: a send in the same turn (New Tab page pick and Send)
  /// leaves its gesture to the session/new just sent (#23031).
  startedThisTurn?: boolean;
};

/// The frame a gesture ticket redeems for (ad349, pane-native transport).
export type GestureIntent =
  | { method: "session/set_mode"; params: { modeId: string } }
  | { method: "session/set_config_option"; params: { configId: string; value: string } }
  | { method: "session/prompt"; params: { promptId: string } };

export type SwitchHandlers = {
  /// Puts prompts a failed or cancelled switch held back into the composer: text joined in order, all
  /// attachments intact.
  restore?(text: string, attachments: ComposerAttachment[]): void;
  /// A switch's session opened (the host persists it as the tab's session).
  opened?(sessionId: string): void;
  /// A pick the agent refused (a model it would not switch to).
  notice?(text: string): void;
  /// Spends the pick gesture with the host (`transport.gesture`), resolving to a single-use ticket
  /// bound to `intent`: the exact frame sent later (method, params without sessionId and _meta). Called
  /// in the pick's handler while the gesture is live; a refusal means none, and the pick applies
  /// without a ticket.
  gesture?(intent: GestureIntent): Promise<string | undefined>;
  /// Keeps the send's gesture for a prompt held behind the folder's trust question so it still goes
  /// after Trust (heldPrompt.ts), bound to `promptId`.
  holdPrompt?(promptId: string): void;
};

function deferred<T>() {
  let resolve!: (value: T) => void;
  const promise = new Promise<T>((done) => (resolve = done));
  return { resolve, promise };
}

/// Whether a live pick (`SwitchView` `model` or `config`) has nothing left to draw on `snapshot`,
/// whose session reports `reported` (HarnessSwitch.reconcile). A snapshot with no session yet
/// settles nothing.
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

function promptInSnapshot(snapshot: Pick<AcpmuxSnapshot, "rows" | "queue">, id: string): boolean {
  const localId = `local-${id}`;
  return (
    snapshot.rows.some((row) => row.id === localId || row.promptId === id || row.queued === id) ||
    snapshot.queue.some((entry) => entry.id === id)
  );
}

function queuedSwitchRow(prompt: QueuedSwitchPrompt): AcpmuxRow {
  return {
    id: `local-${prompt.id}`,
    // The sent prompt keeps this id as version 1, so its row redraws once sent.
    version: 0,
    at: prompt.at,
    kind: "user",
    ...sentRowContent(prompt.text, [...prompt.attachments]),
    pending: true,
    queued: prompt.id,
  };
}

/// `settling` minus picks with nothing left to draw: the session reports a value other than the
/// replaced one, or the pane shows another chat. Same object when unchanged; undefined when none
/// is left.
function settledPicks(
  snapshot: Pick<AcpmuxSnapshot, "sessionId" | "summary" | "rows" | "queue">,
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
  const prompts = settling.prompts?.filter((prompt) => !promptInSnapshot(snapshot, prompt.id));
  const keptPrompts = prompts?.length ? prompts : undefined;
  if (
    model === settling.model &&
    mode === settling.mode &&
    options.length === settling.options.length &&
    (keptPrompts?.length ?? 0) === (settling.prompts?.length ?? 0)
  )
    return settling;
  if (!model && !mode && !options.length && !keptPrompts) return undefined;
  return {
    sessionId: settling.sessionId,
    ...(model && { model }),
    ...(mode && { mode }),
    options,
    ...(keptPrompts && { prompts: keptPrompts }),
  };
}

type QueuedPromptView = NonNullable<SwitchView["intent"]>["queued"][number];
const EMPTY_QUEUED_VIEW: readonly never[] = Object.freeze([]);

export class HarnessSwitch {
  private intent?: Intent;
  private modelPick?: SwitchView["model"];
  private configPick?: SwitchView["config"];
  private settling?: Settling;
  private port?: SwitchPort;
  private generation = 0;
  private current: SwitchView = {};
  private listeners = new Set<() => void>();
  private listenersSnapshot: (() => void)[] | null = null;
  /// The empty session the pane left for the current intent: switching back reuses it.
  private left?: { sessionId: string; harness?: string };
  /// The permission mode last picked or run on each harness in this pane: switching away and back
  /// restores it, as the model is.
  private modes = new Map<string, string>();
  private hintTarget?: string;
  private cancelHint?: () => void;
  private lastHint?: { harness: string; at: number };
  private handlers: SwitchHandlers = {};

  constructor(private readonly clock: SwitchClock = browserSwitchClock) {
    // A pending chat's access chip draws acpmux's kept answer (`applySwitch`): ask again when it may
    // have changed, redraw when it did.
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
    this.listenersSnapshot = null;
    return () => {
      if (this.listeners.delete(listener)) this.listenersSnapshot = null;
    };
  };
  readonly view = (): SwitchView => this.current;

  /// Drops a live model or config pick once nothing is left to draw: the session reports the picked
  /// value, or the agent answered and the session reports a value other than the one the pick left
  /// (changed elsewhere: another window, CLI, peer, restart), or the pane shows another chat. A pick
  /// kept past these redrew over the session's value after a restore, reconnect or return, so the
  /// chip named a model or level the chat no longer ran (Leo 2026-11-11: "switching models between
  /// chats, and then the model picker state gets [messed up]").
  reconcile(snapshot: AcpmuxSnapshot): void {
    const model = this.modelPick && settledPick(snapshot, this.modelPick, snapshot.summary?.model);
    const config =
      this.configPick &&
      settledPick(
        snapshot,
        this.configPick,
        snapshot.summary?.configOptions?.find((item) => item.id === this.configPick?.configId)?.currentValue,
      );
    const settling = this.settling && settledPicks(snapshot, this.settling);
    if (!model && !config && settling === this.settling) return;
    if (model) this.modelPick = undefined;
    if (config) this.configPick = undefined;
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
    // A chat on another machine whose start answered on a connection that dropped: the new connection
    // already shows that empty same-agent chat, so take it instead of starting again, which the machine
    // refuses (false failure, cx-k21v).
    if (intent && !intent.sessionId && port.startsOnSend?.()) {
      const shown = port.shown();
      if (shown?.empty && (!shown.harness || shown.harness === intent.harness)) intent.sessionId = shown.sessionId;
    }
    if (intent && intent.phase !== "failed" && intent.phase !== "trust" && !intent.running) void this.run(intent);
  }
  /// The connection dropped: in-flight work runs again on the next client.
  disconnect(port?: SwitchPort): void {
    if (port && this.port !== port) return;
    this.port = undefined;
    if (this.intent) this.intent.running = undefined;
  }

  /// Picks `harness` for a new chat in `cwd`, else the shown chat's folder. Draws it now; resolves
  /// with the session once open (undefined if replaced, cancelled or failed). `deferred`: the pane
  /// stays put (New Tab page, cx-e2aa) and the chat shows with the next prompt. `model`: a model row of
  /// `harness`; the new chat starts on it and draws it now. `options`: config picks made with it (a
  /// typed combo's effort and Fast, heldOptions.ts), held and applied before the first prompt.
  switchTo(
    harness: string,
    folder?: string | null,
    options: {
      deferred?: boolean;
      model?: string;
      options?: Readonly<Record<string, string>>;
      /// Sent to the opened chat whether or not it lists them (`Intent.direct`).
      direct?: Readonly<Record<string, string>>;
      /// With no folder: the chat works in no project, not in the workspace's folder (`SwitchPort.create`).
      noProject?: boolean;
      /// The new chat's mode, held like `pickMode`'s but with its gesture ticket taken before the start goes out:
      /// a ticket asked for after `session/new` found the gesture already spent, and the mode was refused.
      mode?: string;
      /// The mode last picked for `harness` in this bucket (newChatMode.ts): restored when switching from
      /// another harness if this pane has no mode recorded for `harness` yet; ignored on a same-harness new chat.
      rememberedMode?: string;
    } = {},
  ): Promise<string | undefined> {
    const previous = this.intent;
    const port = this.port;
    const shownSession = port?.shown();
    // `null`: a new chat with no folder (startFolderModel newChatFolder). acpmux's host fills it; an
    // earlier start's folder never carries over, so a refused folder (a tab's inherited `~`) never
    // reaches the next start (cmux#40938). A folder refused with `transport.path_outside_roots` is
    // never carried either: only one the person names again, via the host's folder grant, starts there.
    const carried = previous ? this.restartFolder(previous) : undefined;
    const cwd =
      folder === null || (folder === undefined && carried === null)
        ? undefined
        : (folder ?? carried ?? shownSession?.cwd);
    const held = Object.entries(options.options ?? {});
    if (previous && previous.harness === harness && previous.phase !== "failed" && previous.cwd === cwd) {
      if (options.model) void this.pickModel(options.model);
      for (const [configId, value] of held) this.pickConfig(configId, value);
      if (options.direct) this.holdDirect(previous, Object.entries(options.direct));
      if (options.mode) this.pickMode(options.mode);
      return previous.done.promise;
    }
    // While the shown session's turn streams (or the pane holds a page), the pick applies next turn.
    const shown = options.deferred ? false : (previous?.shown ?? !(port?.turnRunning() ?? false));
    // Back to the harness of the session still on screen: nothing to switch. Held options are not
    // sent here: the composer sends a combo's effort and Fast to the live session once it reports the
    // picked model (ComposerPickers `crossing`). Sending them here too raced that and went out twice.
    if (!shown && previous && shownSession?.harness === harness) {
      this.cancel();
      if (options.model && options.model !== shownSession.model)
        void this.pickModel(options.model, { sessionId: shownSession.sessionId, model: shownSession.model });
      return Promise.resolve(shownSession.sessionId);
    }
    const done = deferred<string | undefined>();
    const model = options.model ?? (previous?.harness === harness ? previous.config.model : undefined);
    // A harness picked without a model: acpmux's rule names the model before the start (`run`), so an
    // account or route move keeps the model that account offers (Leo 2026-12-08: "didnt i say we want
    // only the account to change, and it'd just inherit the exact same options?").
    const leaving = previous ? previous.harness : shownSession?.harness;
    const leftModel = previous ? previous.config.model : shownSession?.model;
    const leftLevel = previous
      ? undefined
      : shownSession?.configOptions?.find((option) => isEffortOption(option))?.currentValue;
    const ruled: Intent["ruled"] =
      !model && leaving && leaving !== harness
        ? {
            current: {
              harness: leaving,
              ...(leftModel ? { model: leftModel } : {}),
              ...(typeof leftLevel === "string" && leftLevel ? { reasoning: leftLevel } : {}),
            },
            change: { kind: "harness", harness },
          }
        : undefined;
    // The harness being left keeps its mode for a switch back: a pending start's pick, else the shown chat's mode.
    const leftHarness = previous ? previous.harness : shownSession?.harness;
    const leftMode =
      previous?.config.mode ?? (shownSession?.harness === leftHarness ? shownSession?.modeId : undefined);
    if (leftHarness && leftMode) this.modes.set(leftHarness, leftMode);
    // Only a switch back from another harness restores a mode: a new chat on the shown harness
    // starts on acpmux's start mode (agent-pane-start-mode-chip).
    const back = leftHarness === harness ? undefined : (this.modes.get(harness) ?? options.rememberedMode);
    const intent: Intent = {
      id: ++this.generation,
      harness,
      cwd,
      shown,
      phase: "starting",
      queued: previous?.queued ?? [],
      // A model or mode picked for one harness does not carry to another; to another folder it does.
      config: {
        ...(previous?.harness === harness ? previous.config : { options: {} }),
        // A model row of this harness, or the caller's `lastOfferedModel`, sets the new chat's model.
        ...(model ? { model } : {}),
        ...(back ? { mode: back } : {}),
      },
      tickets: previous?.harness === harness ? previous.tickets : new Map(),
      done,
      ...(ruled ? { ruled } : {}),
    };
    // A start again (Retry, another folder) on the same harness keeps them.
    const direct = options.direct
      ? Object.entries(options.direct)
      : previous?.harness === harness
        ? previous.direct
        : undefined;
    if (direct?.length) this.holdDirect(intent, direct);
    if (options.noProject && cwd === undefined) intent.noProject = true;
    // The restored mode takes its gesture ticket now, in the pick's handler.
    if (back) intent.tickets.set("mode", this.takeTicket({ method: "session/set_mode", params: { modeId: back } }));
    if (options.mode) {
      intent.config = { ...intent.config, mode: options.mode };
      intent.tickets.set("mode", this.takeTicket({ method: "session/set_mode", params: { modeId: options.mode } }));
    }
    if (previous) this.retire(previous, false);
    this.modelPick = undefined;
    this.configPick = undefined;
    this.settling = undefined;
    this.intent = intent;
    // Each held option takes its gesture ticket now, in the pick's handler.
    for (const [configId, value] of held) this.holdConfig(intent, configId, value);
    if (shown && shownSession && !previous) {
      this.left = shownSession.empty ? { sessionId: shownSession.sessionId, harness: shownSession.harness } : undefined;
      port?.leave();
    }
    // Back to the empty chat the pane just left on that harness: reuse it.
    if (shown && this.left && this.left.harness === harness) {
      intent.sessionId = this.left.sessionId;
      intent.reused = true;
    }
    this.cancelHintTimer();
    this.changed();
    // Before session/new: acpmux's answer under its current rules.
    if (!intent.reused) void askStartMode(intent.harness, intent.cwd);
    intent.startedThisTurn = true;
    this.clock.schedule(() => (intent.startedThisTurn = false), 0);
    void this.run(intent);
    return done.promise;
  }

  /// A prompt sent from the composer. Returns undefined when no switch holds it (caller sends as
  /// usual), else a promise that settles as the send would.
  /// `promptId`: a seeded prompt's own id (its host ticket is bound to it, cx-k21v gap 4).
  /// `byPerson`: the person's Enter or click sent it, so its gesture may become the ticket; false
  /// for seeded or scripted sends, including any carrying a seeded prompt's id.
  /// `bound`: the ticket the composer bound to `promptId` at Enter for a send held for files
  /// (Composer `onBindSendGesture`). The prompt uses it and asks for no other: the host may have
  /// no grant left (a pasted image's upload spends it).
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
    if (attachments.length) void primeSentImages(attachments);
    intent.queued = [...intent.queued, queued];
    if (bound && this.port) queued.ticket = { port: this.port, value: bound.catch(() => undefined) };
    // A prompt sent while waiting for the trust answer keeps this send's gesture for after Trust
    // (first held prompt only: one ticket per send). One with a bound ticket takes no other.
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
      // passes it to this prompt as its start credit.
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

  /// A model pick. While a switch is pending it is recorded for the new session; in a live session
  /// it draws at once and goes to the agent, reverting on refusal. Resolves whether the pick holds:
  /// false if refused or no session took it.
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
    this.configPick = undefined;
    // The person's pick now is what the chip draws; no earlier held pick draws over it.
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
  /// A permission mode or config pick while a switch is pending; false otherwise.
  /// A held pick takes a gesture ticket at once (pane-native transport); a live pick needs none.
  pickMode(mode: string): boolean {
    if (!this.intent) return false;
    this.intent.config = { ...this.intent.config, mode };
    this.intent.tickets.set("mode", this.takeTicket({ method: "session/set_mode", params: { modeId: mode } }));
    this.changed();
    return true;
  }
  pickConfig(configId: string, value: string, live?: { sessionId: string; current?: string }): boolean {
    if (!this.intent) {
      const port = this.port;
      if (!port || !live) return false;
      const pick = { sessionId: live.sessionId, configId, from: live.current, value };
      this.configPick = pick;
      this.modelPick = undefined;
      this.settling = undefined;
      this.changed();
      void port.setConfig(configId, value).then(
        () => {
          if (this.configPick !== pick) return;
          this.configPick = { ...pick, answered: true };
          this.changed();
        },
        (error) => {
          if (this.configPick !== pick) return;
          this.configPick = undefined;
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

  /// Records a config pick on `intent`, with its gesture ticket.
  private holdConfig(intent: Intent, configId: string, value: string): void {
    intent.config = { ...intent.config, options: { ...intent.config.options, [configId]: value } };
    intent.tickets.set(
      `config:${configId}`,
      this.takeTicket({ method: "session/set_config_option", params: { configId, value } }),
    );
  }

  /// Direct options take their gesture tickets now, in the start's handler, as held picks do: the native relay
  /// lets an option through only on the ticket of its exact pick.
  private holdDirect(intent: Intent, direct: [string, string][]): void {
    intent.direct = direct;
    for (const [configId, value] of direct)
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

  /// Cancel on a queued prompt: it returns to the composer. The harness keeps starting.
  cancelQueued(id: string): void {
    const intent = this.intent;
    const prompt = intent?.queued.find((candidate) => candidate.id === id);
    if (!intent || !prompt) return;
    intent.queued = intent.queued.filter((candidate) => candidate !== prompt);
    this.handlers.restore?.(prompt.text, prompt.attachments);
    // Back in the composer (`handedBack`): the sender restores nothing.
    prompt.reject(Object.assign(startCancelled(), { handedBack: true }));
    this.changed();
  }

  /// The composer's Stop while the shown chat's prompts wait for its agent: all go back to the
  /// composer in order. The harness keeps starting. False when no prompt waits (Stop then stops the turn).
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

  /// After the folder's Trust answer: the waiting switch restarts the same harness and folder and
  /// sends its kept prompts once (the trust route's re-run, direct.ts).
  resumeAfterTrust(): void {
    const intent = this.intent;
    if (intent?.phase !== "trust") return;
    intent.phase = "starting";
    this.changed();
    void this.run(intent);
  }

  /// Retry after a failure: restarts the harness (the prompt stays in the composer).
  retry(): void {
    const intent = this.intent;
    if (intent?.phase === "failed")
      void this.switchTo(intent.harness, this.restartFolder(intent), { deferred: !intent.shown });
  }

  /// The user went elsewhere (another session, fork, default new chat): the switch ends and queued
  /// prompts return to the composer.
  /// New Tab page closed (cx-e2aa): an unshown switch (no prompt sent) ends and its session is
  /// discarded. A shown switch is the chat's own.
  cancelDeferred(): void {
    if (this.intent && !this.intent.shown) this.cancel();
  }

  /// The local session a pick on a sessionless page started (e.g. a GPT-6.1 Sol row on a Claude
  /// page), once its start settles: undefined if no pick is held, it started none (failed, awaits
  /// Trust, starts on first send) or `timeoutMs` passed. A Cloud start from that page names it as
  /// `replacesChat`, so the host's hold (AcpmuxPaneReplacements) doesn't refuse it as "a chat is
  /// already starting in this tab" (cmux#45946).
  pickSession(timeoutMs: number): Promise<string | undefined> {
    const settled = (): { sessionId?: string } | undefined => {
      const intent = this.intent;
      if (!intent || intent.phase === "failed" || intent.phase === "trust") return {};
      if (intent.sessionId) return { sessionId: intent.sessionId };
      // Nothing is starting it: no client runs it (starts on first send, or no connection).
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
    this.configPick = undefined;
    this.settling = undefined;
    this.left = undefined;
    this.changed();
  }

  /// The picker highlight rests on `harness` (pointer, arrows, or choices opening on it). Debounced;
  /// a repeat within PREWARM_REPEAT_MS and the pane's own harness are not sent. The hint names the
  /// folder a switch would use.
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

  /// Ends `intent`: discards its started, never-opened session and settles what waits on it.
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

  /// A step answered on a client the switch no longer runs on (connection dropped or replaced): the
  /// connected client, if any, reruns the start; else `connect` does when one comes. A reconnect
  /// during the old step left it to that step.
  private runOnNextClient(intent: Intent): void {
    if (this.port && !intent.running && intent.phase !== "failed" && intent.phase !== "trust") void this.run(intent);
  }

  /// A start whose acpmux connection was lost before the pane replaced it: no failure, no card.
  /// Prompts stay held, the switch stays starting; a reconnect runs it on the next client
  /// (`connect`), meanwhile it asks this client again at 1 s, 2 s, ... up to 15 s while current.
  private retryAfterLoss(intent: Intent, port: SwitchPort, error: unknown): void {
    // The app's log still says what failed (#44964).
    logStartFailure(intent.harness, intent.sessionId, startFailureCause(error));
    const delay = Math.min((intent.lossRetry?.delay ?? 500) * 2, 15_000);
    if (intent.lossRetry) clearTimeout(intent.lossRetry.timer);
    const timer = setTimeout(() => {
      if (this.intent === intent && this.port === port) this.runOnNextClient(intent);
    }, delay);
    intent.lossRetry = { timer, delay };
  }

  /// Takes acpmux's answer for a harness picked without a model: its model starts the chat and draws
  /// now, and its reason (another model, because the account does not offer this one) is said once.
  private takeRule(intent: Intent, answer: RuleOutcome | undefined): void {
    const model = answer?.pick.harness === intent.harness ? answer.pick.model : undefined;
    if (!model || intent.config.model) return;
    intent.config = { ...intent.config, model };
    if (answer?.reason) {
      intent.pickReason = answer.reason;
      this.handlers.notice?.(answer.reason);
    }
    this.changed();
  }

  private async run(intent: Intent): Promise<void> {
    const port = this.port;
    if (!port || intent.running) return;
    if (intent.lossRetry) clearTimeout(intent.lossRetry.timer);
    let sessionId = intent.sessionId;
    // A chat on another machine starts with the first send, never a pick (cx-k21v).
    if (!sessionId && intent.queued.length === 0 && port.startsOnSend?.()) return;
    intent.running = port;
    if (!sessionId && intent.ruled) {
      const ruled = intent.ruled;
      const answer = port.nextPick
        ? await port.nextPick(ruled.current, ruled.change).catch(() => undefined)
        : undefined;
      // Replaced, cancelled or moved to another client while acpmux answered: that run goes on, and
      // asks the rule again on the next client (an acpmux restarted mid-pick answers it there; dropping
      // the ask started the chat on acpmux's own default model instead of the rule's).
      if (this.intent !== intent || intent.running !== port) return;
      intent.ruled = undefined;
      this.takeRule(intent, answer);
    }
    if (!sessionId) {
      // A start that never answers fails into the switch's card with Retry and held prompts back in
      // the composer, not under a Thinking line forever (cmux#55755).
      let expired = false;
      const stopDeadline = this.clock.schedule(() => {
        if (this.intent !== intent || intent.running !== port || intent.phase !== "starting") return;
        expired = true;
        intent.running = undefined;
        this.fail(intent, new Error(t("switch.startTimedOut", { agent: agentName(intent.harness) })));
      }, START_DEADLINE_MS);
      try {
        sessionId = await port.create(intent.harness, intent.cwd, intent.config.model, intent.noProject);
      } catch (error) {
        stopDeadline();
        if (expired) return;
        if (intent.running === port) intent.running = undefined;
        // A dropped connection is not a failure: the next client reruns it.
        if (this.intent !== intent) return;
        if (this.port !== port) return this.runOnNextClient(intent);
        if (isConnectionLoss(error)) return this.retryAfterLoss(intent, port, error);
        this.fail(intent, error);
        return;
      }
      stopDeadline();
      // Answered after the deadline failed it or a newer pick: nobody uses that session.
      if (expired || this.intent !== intent) {
        if (sessionId) port.discard(sessionId);
        return;
      }
      if (!sessionId) {
        if (intent.running === port) intent.running = undefined;
        // A client dropped or replaced while `session/new` was out answers no session (direct.ts
        // startSession on a closed client): not a failure, the next client reruns the start. Failing
        // showed "cmux did not start a session" though acpmux had started it (Leo, 2026-11-17: "i also
        // ran into this error jsut now when starting a chat!").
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
    // A newer open of this chat won (its store sub fell and reopened, issue 44964): if the chat is
    // on screen and attached, the start counts as opened, not "cmux did not start a session".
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
    let live = port.shown();
    let switchesModel = false;
    // What the agent answered for, drawn over the session's reports until they name it (`Settling`).
    const settled: { model?: Settling["model"]; mode?: Settling["mode"]; options: Settling["options"][number][] } = {
      options: [],
    };
    let appliedModel = live?.model;
    while (intent.config.model && intent.config.model !== appliedModel) {
      const model = intent.config.model;
      try {
        await port.setModel(model);
      } catch (error) {
        if (this.intent !== intent) return;
        if (intent.config.model !== model) continue;
        intent.running = undefined;
        this.fail(intent, new Error(switchFailedText("model", model, error)));
        return;
      }
      if (this.intent !== intent || this.port !== port) return;
      appliedModel = model;
      switchesModel = true;
      settled.model = { ...(live?.model !== undefined && { from: live.model }), value: model };
    }
    const { mode, options } = intent.config;
    const updated = port.shown();
    if (switchesModel && updated?.model === appliedModel) {
      live = updated;
      switchesModel = false;
    }
    const applied: Promise<void>[] = [];
    // A pick the host refuses (transport refusal) says so; other refusals stay quiet.
    // The notice names the option and the choice as the menu showed them ("Couldn't set Effort to High: ..."),
    // never the bare reason, which said to click "the choice" again without saying which.
    const pickRefused = (configId: string, value: string) => (error: unknown) => {
      if (!isHostRefusal(error)) return;
      const option = live?.configOptions?.find((item) => item.id === configId);
      const choice = option?.options?.find((item) => item.value === value)?.name || value;
      this.handlers.notice?.(optionFailedText(option?.name || undefined, choice, error));
    };
    const ticket = (key: string) => intent.tickets.get(key) ?? Promise.resolve(undefined);
    // A pick held before the session named its options (a New Tab combo's effort or Fast) goes under
    // the opened session's own option id and value; with no such option or value, or an empty list,
    // it is not sent. If the attach carried no list at all (older acpmux, port that can't read it),
    // picks go as held and the agent answers. After a model switch the listed levels were the old
    // model's: an effort goes under the session's effort option whatever it listed.
    const offered = live?.configOptions;
    // A held mode the agent refuses always says so: a company-managed Mac's Claude Code settings can
    // disable a mode, leaving the chat on another with no reason.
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
      // Claude Code reports a chat on Ultracode as its effort at Extra High with its Ultracode switch on,
      // never as effort "ultracode": a held Ultracode is checked and drawn by that switch, so one already
      // on is not sent again and the drawn pick settles once the switch reports on.
      const ultracodeWasOn =
        isEffortOption({ id: pick.configId }) &&
        pick.value !== ULTRACODE &&
        offered?.find((option) => option.id === ULTRACODE)?.currentValue === "on";
      const switchId =
        pick.value === ULTRACODE && offered?.some((option) => option.id === ULTRACODE) ? ULTRACODE : undefined;
      const drawn = switchId ? { configId: ULTRACODE, value: "on" } : pick;
      const current = offered?.find((option) => option.id === drawn.configId)?.currentValue ?? undefined;
      if (!switchesModel && !ultracodeWasOn && current === drawn.value) continue;
      // The ticket is bound to this config pick. `heldOptionPick` may rename an effort or Fast option
      // to the opened harness's id; the native relay accepts those aliases.
      applied.push(
        ticket(`config:${configId}`)
          .then((t) => port.setConfig(pick.configId, pick.value, t))
          .then(
            () => {
              if (current !== drawn.value)
                settled.options.push({
                  configId: drawn.configId,
                  ...(current !== undefined && { from: current }),
                  value: drawn.value,
                });
              if (ultracodeWasOn) settled.options.push({ configId: ULTRACODE, from: "on", value: "off" });
            },
            pickRefused(pick.configId, pick.value),
          ),
      );
    }
    for (const [configId, value] of intent.direct ?? [])
      applied.push(
        ticket(`config:${configId}`)
          .then((t) => port.setConfig(configId, value, t))
          .catch(pickRefused(configId, value)),
      );
    // Prompts go after the picks, so the first turn runs on what the user chose.
    await Promise.all(applied);
    if (this.intent !== intent) return;
    if (settled.model || settled.mode || settled.options.length) this.settling = { sessionId: opened, ...settled };
    // A ticket from an earlier connection cannot cross a reconnect. Sending without it would recreate
    // the failed bubble, so return the prompts to the composer; the next Enter starts a fresh switch.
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
    // Each prompt goes with its own ticket: the first send's (#23031), or the composer's bound at
    // Enter for a send held for files. Without one it uses the port's live-gesture path.
    // A prompt joining while these resolve gets its own collected before any goes.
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
    // A pick can also arrive while an option or gesture ticket is pending.
    if (intent.config.model && intent.config.model !== appliedModel) {
      intent.running = undefined;
      return this.run(intent);
    }
    const queued = intent.queued;
    intent.queued = [];
    const handedPrompts = queued.map(({ id, text, attachments, at }) => ({ id, text, attachments, at }));
    if (settled.model || settled.mode || settled.options.length || handedPrompts.length) {
      this.settling = {
        sessionId: opened,
        ...settled,
        ...(handedPrompts.length ? { prompts: handedPrompts } : {}),
      };
    }
    this.intent = undefined;
    for (const prompt of queued) {
      port.send(prompt.text, prompt.attachments, prompt.id, tickets.get(prompt)).then(
        (value) => {
          this.dropSettlingPrompt(opened, prompt.id);
          prompt.written?.();
          prompt.resolve(value);
        },
        (error) => {
          this.dropSettlingPrompt(opened, prompt.id);
          prompt.reject(error);
        },
      );
    }
    this.changed();
    intent.done.resolve(opened);
  }

  /// Drops a handed-off prompt once its send settles (or fails), when `reconcile` has not already seen it.
  private dropSettlingPrompt(sessionId: string, promptId: string): void {
    const settling = this.settling;
    if (!settling || settling.sessionId !== sessionId || !settling.prompts?.length) return;
    const nextPrompts = settling.prompts.filter((prompt) => prompt.id !== promptId);
    if (nextPrompts.length === settling.prompts.length) return;
    if (!settling.model && !settling.mode && !settling.options.length && nextPrompts.length === 0) {
      this.settling = undefined;
    } else {
      const { prompts: _dropped, ...rest } = settling;
      this.settling = nextPrompts.length ? { ...rest, prompts: nextPrompts } : rest;
    }
    this.changed();
  }

  /// Prompts returned to the composer with their attachments.
  private handBack(prompts: Queued[]): void {
    this.handlers.restore?.(
      prompts.map((prompt) => prompt.text).join("\n\n"),
      prompts.flatMap((prompt) => prompt.attachments),
    );
  }

  private fail(intent: Intent, error: unknown): void {
    // Trust is a separate binary decision in the pane: its question owns the next step, never a
    // generic "Couldn't start" card. The switch keeps harness, folder and prompts and waits; Trust
    // reruns it (`resumeAfterTrust`) and sends them once (cx-nn3e).
    if (isTrustRefusal(error)) {
      intent.phase = "trust";
      intent.error = undefined;
      intent.code = undefined;
      intent.signInExpired = undefined;
      intent.cause = undefined;
      // The Trust click's gesture goes to the answer; the prompt keeps its own send's.
      const first = intent.queued[0];
      if (first && !first.ticket) this.handlers.holdPrompt?.(first.id);
      this.changed();
      return;
    }
    intent.phase = "failed";
    // acpmux's spawn error is only the io error ("No such file or directory"), same for a missing CLI
    // and a gone folder; its `recovery` says which, so the card reads both: a missing agent gets
    // Install, not a dead end.
    const typed = error as { errorKind?: unknown; recovery?: unknown } | undefined;
    const recovery =
      typed?.errorKind === "spawn.failed" && typeof typed.recovery === "string" ? typed.recovery : undefined;
    const baseError = startErrorMessage(error) || t("switch.unknownError");
    intent.error = recovery ? `${baseError}\n${recovery}` : baseError;
    intent.code = startFailureCode(error);
    // The cause stays under Details and goes to the app's log with the chat, so a start failing for
    // every agent at once is distinguishable (#44964).
    intent.cause = startFailureCause(error);
    logStartFailure(intent.harness, intent.sessionId, intent.cause);
    // An agent not signed in: cmux-tui codes it for another machine; acpmux on this Mac gives
    // `data.reason` only. Either is the one sign-in code the card reads (hq#11225).
    const signIn = error as { reason?: unknown; errorKind?: unknown } | undefined;
    if (intent.code === SIGN_IN_REQUIRED || signIn?.reason === SIGN_IN_REASON) {
      intent.code = SIGN_IN_REQUIRED;
      intent.signInExpired = signIn?.errorKind === "auth.expired" ? true : undefined;
    } else intent.signInExpired = undefined;
    // A missing agent or unserved model route: cmux-tui codes them for another machine; acpmux here
    // gives `data.reason` only. Either reads as one code (hq#11225).
    if (!intent.code && typeof signIn?.reason === "string") {
      if (signIn.reason === NOT_INSTALLED_REASON) intent.code = HARNESS_MISSING;
      else if (ROUTE_REASONS.has(signIn.reason)) intent.code = ROUTE_UNAVAILABLE;
    }
    if (intent.queued.length) {
      this.handBack(intent.queued);
      // Prompts are back in the composer (`handedBack`); acpmux's refusal reason rides along.
      const refusal = error as { reason?: unknown } | undefined;
      const reason = Object.assign(new Error(intent.error), {
        handedBack: true,
        ...(typeof refusal?.reason === "string" ? { reason: refusal.reason } : {}),
        // The cause, for a caller's own card (New Tab's): startFailureCause reads it back.
        ...(intent.cause ? { startCause: intent.cause } : {}),
        // Its code, apart from `code` (a handed-back prompt's failure reads `code`): read back through
        // startFailureCode so New Tab words the start as this card does.
        ...(intent.code ? { startCode: intent.code } : {}),
      });
      for (const prompt of intent.queued) prompt.reject(reason);
      intent.queued = [];
    }
    this.changed();
    intent.done.resolve(undefined);
  }

  /// Where an ended start restarts (Retry, a send after failure, a pick naming no folder): its own
  /// folder, unless the pane refused it (`transport.path_outside_roots`). Then the pane's current
  /// start folder, or `null` (host fills it), never the refused one (cmux#40938).
  private restartFolder(intent: Intent): string | null | undefined {
    if (!refusedFolder(intent)) return intent.cwd;
    const start = this.port?.startFolder?.();
    return start && start !== intent.cwd ? start : null;
  }

  private changed(): void {
    const intent = this.intent;
    let queuedView: QueuedPromptView[] | undefined;
    if (intent) {
      if (intent.queued.length > 0) {
        queuedView = [];
        for (let i = 0; i < intent.queued.length; i += 1) {
          const item = intent.queued[i]!;
          queuedView.push({ id: item.id, text: item.text, attachments: item.attachments, at: item.at });
        }
      } else {
        queuedView = EMPTY_QUEUED_VIEW as unknown as QueuedPromptView[];
      }
    }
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
          queued: queuedView!,
          config: intent.config,
          cwd: intent.cwd,
          ...(intent.pickReason && { pickReason: intent.pickReason }),
        },
      }),
      ...(this.modelPick && { model: this.modelPick }),
      ...(this.configPick && { config: this.configPick }),
      ...(this.settling && { settling: this.settling }),
    };
    if (this.listeners.size === 0) return;
    if (this.listenersSnapshot === null) {
      const snap: (() => void)[] = [];
      for (const listener of this.listeners) snap.push(listener);
      this.listenersSnapshot = snap;
    }
    const snap = this.listenersSnapshot;
    for (let i = 0; i < snap.length; i += 1) snap[i]!();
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
  rememberedModel?: string | null,
): string | undefined {
  const profile = profiles.get(harness);
  const started = catalog.find((entry) => entry.id === harness)?.start;
  const start = newTab && started?.newTab ? started.newTab : started;
  // Any explicit start model is authoritative. In particular, a catalog default must agree with
  // the model acpmux starts, rather than being replaced by a stale last pick in this page.
  const decided = start?.model ? start.model : undefined;
  const picked =
    rememberedModel !== undefined
      ? offeredModel(harness, catalog, rememberedModel ?? undefined)
      : lastOfferedModel(harness, catalog, folder);
  // An explicit picker choice is the user's current intent, so it must win over a stale
  // saved/profile default. When no choice was supplied, preserve the saved/profile precedence.
  const remembered = rememberedModel !== undefined ? picked : undefined;
  return (
    remembered ??
    decided ??
    picked ??
    start?.model ??
    profile?.startModel ??
    profile?.model ??
    catalog.find((entry) => entry.id === harness)?.models[0]?.id
  );
}

function offeredModel(harness: string, catalog: Catalog, picked: string | undefined): string | undefined {
  if (!picked || isDefaultChoice({ id: picked })) return undefined;
  const models = catalog.find((entry) => entry.id === harness)?.models ?? [];
  return models.length === 0 || models.some((model) => model.id === picked) ? picked : undefined;
}

/// The model last picked on `harness` in `folder` (lastPick.ts), if the harness still offers it.
export function lastOfferedModel(harness: string, catalog: Catalog, folder?: string): string | undefined {
  return offeredModel(harness, catalog, lastModel(harness, folder));
}

/// `raw` with a finished switch's picks and handed-off prompts drawn until the session reports them (`Settling`).
function withSettling(raw: AcpmuxSnapshot, settling: Settling | undefined): AcpmuxSnapshot {
  if (!settling || raw.sessionId !== settling.sessionId) return raw;
  const summary = raw.summary;
  const replaces = (pick: { from?: string; value: string } | undefined, reported: string | undefined) =>
    pick !== undefined && reported === pick.from && reported !== pick.value;
  let nextSummary = summary;
  if (summary && summary.sessionId === settling.sessionId) {
    if (replaces(settling.model, summary.model))
      nextSummary = { ...nextSummary!, model: settling.model!.value, confirmedModel: summary.model };
    if (summary.modes && replaces(settling.mode, summary.modes.currentModeId))
      nextSummary = { ...nextSummary!, modes: { ...summary.modes, currentModeId: settling.mode!.value } };
    if (summary.configOptions && settling.options.length) {
      let configOptions: typeof summary.configOptions | undefined;
      for (let i = 0; i < summary.configOptions.length; i += 1) {
        const option = summary.configOptions[i]!;
        let pick: (typeof settling.options)[number] | undefined;
        for (let j = 0; j < settling.options.length; j += 1) {
          if (settling.options[j]!.configId === option.id) {
            pick = settling.options[j];
            break;
          }
        }
        if (pick && replaces(pick, option.currentValue)) {
          configOptions ??= summary.configOptions.slice();
          configOptions[i] = { ...option, currentValue: pick.value };
        }
      }
      if (configOptions) nextSummary = { ...nextSummary!, configOptions };
    }
  }
  let pendingRows: AcpmuxRow[] | undefined;
  if (settling.prompts) {
    for (let i = 0; i < settling.prompts.length; i += 1) {
      const prompt = settling.prompts[i]!;
      if (!promptInSnapshot(raw, prompt.id)) {
        pendingRows ??= [];
        pendingRows.push(queuedSwitchRow(prompt));
      }
    }
  }
  if (nextSummary === summary && !pendingRows) return raw;
  const result: AcpmuxSnapshot = { ...raw };
  if (nextSummary !== summary) result.summary = nextSummary;
  if (pendingRows) result.rows = [...raw.rows, ...pendingRows];
  return result;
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
    const summary = base.summary;
    if (
      pick &&
      summary &&
      summary.sessionId === pick.sessionId &&
      summary.model !== pick.model &&
      (summary.model === pick.from || !pick.answered)
    )
      return { ...base, summary: { ...summary, model: pick.model, confirmedModel: summary.model } };
    const config = view.config;
    if (!config || !summary || summary.sessionId !== config.sessionId) return base;
    const option = summary.configOptions?.find((item) => item.id === config.configId);
    if (!option || option.currentValue === config.value) return base;
    // Answered, and the session reports another value than the pick left: it is the session's.
    if (config.answered && option.currentValue !== config.from) return base;
    return {
      ...base,
      summary: {
        ...summary,
        configOptions: summary.configOptions?.map((item) =>
          item.id === config.configId ? { ...item, currentValue: config.value } : item,
        ),
      },
    };
  }
  const entry = catalog.find((candidate) => candidate.id === intent.harness);
  const name = agentName(intent.harness, entry?.name);
  const attached = intent.shown && intent.sessionId !== undefined && raw.sessionId === intent.sessionId;
  const live = attached ? raw.summary : undefined;
  const profile = profiles.get(intent.harness);
  const config = intent.config;
  const predicted = config.model ?? live?.model ?? defaultModel(intent.harness, catalog, profiles, intent.cwd);
  // Before the session reports, use the mode acpmux answers it will start in (`_acpmux/start_mode`,
  // kept per harness and folder), never the last chat's mode or another folder's answer.
  const modes =
    live?.modes ??
    (profile?.modes && {
      ...profile.modes,
      currentModeId:
        raw.origin === "remote" || raw.origin === "peer"
          ? undefined
          : exactStartMode(intent.harness, intent.cwd)?.modeId,
    });
  // A held mode with no modes to name it (first chat on this page, session not attached) is named
  // from the harness's own mode rows (harnessAccess.ts: reported modes or family menu), so the
  // access chip survives into the chat's first frames for every harness, not only Claude and Codex.
  const heldRows =
    !modes && config.mode ? harnessModeRows(intent.harness, catalog, profiles, [config.mode]).listed : [];
  const heldModes =
    heldRows.length > 0
      ? {
          availableModes: heldRows.map(({ id, name, description }) => ({
            id,
            name: name || id,
            ...(description ? { description } : {}),
          })),
        }
      : undefined;
  const reported = live?.configOptions ?? profile?.configOptions;
  let heldEffortId: string | undefined;
  let heldEffortVal: string | undefined;
  let heldFastId: string | undefined;
  let heldFastVal: string | undefined;
  let hasHeldOptions = false;
  for (const id in config.options) {
    if (!Object.hasOwn(config.options, id)) continue;
    hasHeldOptions = true;
    if (heldEffortId === undefined && isEffortOption({ id })) {
      heldEffortId = id;
      heldEffortVal = config.options[id];
    }
    if (heldFastId === undefined && isFastModeOption({ id })) {
      heldFastId = id;
      heldFastVal = config.options[id];
    }
  }
  // A held effort with no effort option is drawn on one built from the picked model's catalog
  // levels, so the chip keeps the picked level, not acpmux's start level.
  const levels =
    heldEffortId !== undefined ? (entry?.models.find((choice) => choice.id === predicted)?.efforts ?? []) : [];
  const withEffort =
    heldEffortId !== undefined && heldEffortVal !== undefined && levels.length > 1 && !reported?.some(isEffortOption)
      ? [
          ...(reported ?? []),
          {
            id: heldEffortId,
            category: "thought_level",
            currentValue: heldEffortVal,
            options: levels.map((value) => ({ value })),
          },
        ]
      : reported;
  // A held Fast with no Fast option (a harness whose last session this page did not see) is drawn on
  // one too: the chip and menu show it held, not the start's off (2026-12-06: a typed Fast on a New
  // Tab showed off after a reopen).
  const withFast =
    heldFastId !== undefined && heldFastVal !== undefined && !withEffort?.some(isFastModeOption)
      ? [
          ...(withEffort ?? []),
          {
            id: heldFastId,
            category: "model_config",
            currentValue: heldFastVal,
            options: [{ value: "off" }, heldFastVal === "off" ? { value: "on" } : { value: heldFastVal }],
          },
        ]
      : withEffort;
  // A held Ultracode (only Claude Code's picks name it) is drawn as Claude Code's session reports it:
  // Extra High, with its Ultracode switch on, which a harness whose last session this page did not
  // see gets here (2026-12-06: "opus ultracode" on a New Tab checked no level).
  const heldUltracode = heldEffortVal === ULTRACODE;
  const configOptions =
    heldUltracode && !withFast?.some((option) => option.id === ULTRACODE)
      ? [
          ...(withFast ?? []),
          { id: ULTRACODE, category: "model_config", currentValue: "on", options: [{ value: "off" }, { value: "on" }] },
        ]
      : withFast;
  let held: Record<string, string> | undefined;
  if (hasHeldOptions) {
    held = { ...config.options };
    for (const configId in config.options) {
      if (!Object.hasOwn(config.options, configId)) continue;
      const value = config.options[configId]!;
      // A session lists its model's levels; a held effort is one the composer offered for the picked model.
      const pick = heldOptionPick(configId, value, configOptions ?? [], { anyEffortLevel: true });
      if (pick && !(pick.configId in held)) held[pick.configId] = pick.value;
      if (heldUltracode && configId === heldEffortId) {
        held[configId] = "xhigh";
        if (pick) held[pick.configId] = "xhigh";
      }
    }
    // A held level other than Ultracode turns the switch the last session reported off: the start sends
    // that level, which leaves Ultracode (Claude Code's effort select takes one or the other).
    if (heldUltracode) held[ULTRACODE] = "on";
    else if (heldEffortId !== undefined && configOptions?.some((option) => option.id === ULTRACODE))
      held[ULTRACODE] = "off";
  }
  const shownModes = modes ?? heldModes;
  const summary: Summary = {
    ...(live ?? { sessionId: "", turnCount: 0, cwd: raw.summary?.cwd ?? intent.cwd }),
    harness: intent.harness,
    model: predicted,
    // Nothing to confirm before a session: the composer sequences picks against what it draws.
    confirmedModel: live ? live.model : predicted,
    modes: shownModes && config.mode ? { ...shownModes, currentModeId: config.mode } : shownModes,
    configOptions: held
      ? configOptions?.map((option) =>
          Object.hasOwn(held, option.id) ? { ...option, currentValue: held[option.id] } : option,
        )
      : configOptions,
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
  // A held prompt reads as sent: no start status (the Thinking line covers it, conversation/turns.ts).
  // It draws what its send's row and acpmux's echo draw (direct/queue.ts `sentRowContent`): pastes and
  // images from the Enter, not words alone (#66280).
  const queued: AcpmuxRow[] = [];
  for (let i = 0; i < intent.queued.length; i += 1) queued.push(queuedSwitchRow(intent.queued[i]!));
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

/// The pane's relay refused the intent's folder (AcpmuxPathPolicy): outside the pane's roots.
function refusedFolder(intent: { phase: string; code?: string; cwd?: string }): boolean {
  return intent.phase === "failed" && intent.code === "transport.path_outside_roots" && !!intent.cwd;
}
