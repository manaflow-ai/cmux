import { announceScroll } from "./threadMinimap/scrollMotion";
import { userScrollIntent } from "./conversation/userScroll";
import * as automation from "./automation";
import type { AcpmuxRow } from "./model";
import type { PermissionDecision } from "./permissions/protocol";
import { acpmuxPerf, frameStats, isBlank, median, round2, typingSummary } from "./perf";
import { chatSnapshotTimes } from "./chatSnapshot/live";
import { openPicker, pickerLabels } from "./pickerOpeners";
import { takeNativePosts } from "./native";
import type { StreamOptions } from "./streamDebug";
import type {
  LoadRunOptions,
  LoadTickOptions,
  LoadToolsOptions,
  SessionChurnOptions,
  LoadStreamStartOptions,
} from "./loadDebug";
import { shownPresence } from "./multiplayer/livePresenceModel";
import { acpWire, type AcpWireLog } from "./wire";
import { tickWatch } from "./tickWatch";
import { focusRoute } from "../../ui/focusRoute";
import { wantAllSessions } from "./sessionPages";
import { followTrace } from "./followTrace";
import { composerChips, composerFrames, layoutWatch, type LayoutWatchOptions } from "./layoutWatch";
import type { IdleProbeOptions } from "./idleProbe";
import { queuedRowsState } from "./queuedRowsState";
import { composerAttachmentsState } from "./composerAttachmentsState";
import { cloudSignedInForDebug } from "./cloudMachines";
import { chipProbe } from "./chipProbe";
import type { SeedSnapshotFields } from "./waitingSteersFixture";
import type { PasteProbeOptions } from "./pasteProbe";
import type { TypingLoadOptions } from "./typingLoadDebug";

// `window.cmuxAcpmuxDebug`, called by the DEBUG `debug.agent_pane` socket
// method. The first measurement call turns on measurement (acpmuxPerf.enabled);
// until then the pane pays nothing for it. openMenu opens a composer menu for
// automation and captures. `acpLog` and `acpLogExport` read the pane's ACP
// wire log (wire.ts), which is always kept.

/// `distance_px` caps how far the fling travels from the bottom (default: to the top of what is loaded), so two
/// chats of different lengths fling at the same speed: one flung bottom-to-top in the same seconds moves as many
/// viewports a frame as it is long, and its frames measure the speed, not the chat.
export type FlingOptions = { nominal_ms?: number; wait?: boolean; distance_px?: number };

export type AcpmuxDebug = {
  /// Replaces the transcript with `count` synthetic rows, with the worked turn of
  /// workedTurn.ts when `fixture` is "worked-turn", or with received agent messages
  /// (incomingFixture.ts) when it is "incoming", or with a turn linking a synthetic pull request page
  /// (linkFixture.ts) when it is "link", or with a turn organized as Claude Code desktop
  /// draws one (organizationFixture.ts) when it is "organization", or with a run of shell calls
  /// summarized as Claude Code desktop summarizes one (toolSummaryFixture.ts) when it is
  /// "tool-summary", or with a shared chat (teammates' prompts, who
  /// answered an ask, who else is here and typing; multiplayer/sharedFixture.ts) when it is "shared",
  /// or with step `count` (0-5, else 0) of the subagent tray's life (subagentsFixture.ts) when it is
  /// "subagents", or with three steers waiting under a running turn (waitingSteersFixture.ts) when it is
  /// "waiting-steers", or with the worked turn under a running goal, the Goal banner over the composer
  /// (goalFixture.ts), when it is "goal", or with two finished subagents whose report cards a capture opens
  /// (subagentReportFixture.ts) when it is "subagent-report", or with a reply holding the user's ```mermaid
  /// chart (mermaidFixture.ts) when it is "mermaid", or with a reply holding a wide screenshot the image viewer
  /// opens (imageFixture.ts) when it is "image", or with `count` synthetic rows whose prompts each carry a
  /// screenshot (imagesFixture.ts) when it is "images".
  seedRows(count?: number, fixture?: string, agents?: number): Promise<Record<string, unknown>>;
  startFling(seconds?: number, options?: FlingOptions): Promise<Record<string, unknown>>;
  flingStats(): Record<string, unknown>;
  perfStats(options?: { raw?: boolean }): Record<string, unknown>;
  /// The transcript's frames while real wheel input scrolls it (tickWatch.ts): starts a watch, or with
  /// `stop` ends it and returns its frames, work, wheel events and the page's own offset writes.
  tickWatch(options?: { stop?: boolean; nominal_ms?: number }): Record<string, unknown>;
  agentLatency(): Record<string, unknown>;
  typingStats(): Record<string, unknown>;
  /// How many typing samples are held now (cheap: no copy), so a bench can wait for its last key's sample.
  typingKeys(): number;
  /** Clears the typing samples; with `draft` N, first types N characters at the prompt's end, so the measured
   *  keys go into a long prompt (one paragraph of words; `chars` is what the prompt then holds). */
  resetTyping(draft?: number): Promise<Record<string, unknown>>;
  /// Opens the composer menu labelled `label` and resolves once it has painted.
  openMenu(label: string): Promise<Record<string, unknown>>;
  /** The newest `limit` wire log entries (all when omitted) and the log's stats. */
  acpLog(options?: { limit?: number }): Record<string, unknown>;
  /** The wire log as JSON Lines. */
  acpLogExport(): string;
  /** Shows `text` as a pane toast, as a refusal or a click's feedback does (captures drive the toasts with it). */
  toast(text: string): Record<string, unknown>;
  /** Selects characters `from` to `to` of the text in the first element matching `selector` (across its lines and
   * child elements), then ends it as a drag does (pointerup), so the selection and its Reply chip show as a
   * person's would: captures of the chat's selection (no drag reaches a Chromium page in a capture slot). */
  selectText(selector: string, from: number, to: number): Record<string, unknown>;
  /** Has the pane read every chat, not only the first page's, as the composer's @ chat search asks
   *  (sessionPages.ts `wantAllSessions`). */
  wantAllSessions(): void;
  /** Automation (automation.ts): the chat state a script reads, and the verbs it drives. */
  chatState(): Record<string, unknown>;
  sendPrompt(text: string): Promise<Record<string, unknown>>;
  newChat(harness?: string, cwd?: string): Promise<Record<string, unknown>>;
  pickFolder(cwd: string): Record<string, unknown>;
  composeSend(text: string): Promise<Record<string, unknown>>;
  runMode(mode?: string): Record<string, unknown>;
  selectSession(sessionId: string): Record<string, unknown>;
  answerPermission(options?: {
    optionId?: string;
    allow?: boolean;
    decision?: PermissionDecision;
  }): Promise<Record<string, unknown>>;
  openChanges(): Record<string, unknown>;
  setModel(model: string, effort?: string): Promise<Record<string, unknown>>;
  models(): Record<string, unknown>;
  /** What moved on the page after it first showed its content, watched for `ms` (layoutWatch.ts). */
  layoutWatch(options?: LayoutWatchOptions): Promise<Record<string, unknown>>;
  /** What the page asks for while nobody touches it, by call site, over `ms` (idleProbe.ts). */
  idleProbe(options?: IdleProbeOptions): Promise<Record<string, unknown>>;
  /** Streams a scripted reply into a long synthetic transcript and reports the frames (streamDebug.ts). */
  stream(options?: StreamOptions): Promise<Record<string, unknown>>;
  /** Opens a mock session of `turns` heavy turns (or `light` ones, two rows each, opened whole), with `queued` prompts
   * waiting in its queue, through the real client (loadDebug.ts). */
  loadSeed(turns?: number, options?: { light?: boolean; queued?: number }): Promise<Record<string, unknown>>;
  /** Streams a turn at full speed into it while scrolling, and reports every frame (loadDebug.ts). */
  loadRun(options?: LoadRunOptions): Promise<Record<string, unknown>>;
  /** Starts a reply streaming into the open load session and returns at once, leaving the scroll to the caller
   * (transcript-scroll-roundtrip.bench.ts STREAM=1); `loadStreamDone` resolves with its counts (loadDebug.ts). */
  loadStreamStart(options?: LoadStreamStartOptions): Promise<Record<string, unknown>>;
  loadStreamDone(): Promise<Record<string, unknown>>;
  typingLoad(options?: TypingLoadOptions): Promise<Record<string, unknown>>;
  /** Scrolls it while a tool call runs and another chat changes, and counts row renders (loadDebug.ts). */
  loadTick(options?: LoadTickOptions): Promise<Record<string, unknown>>;
  /** Changes listed sessions at a steady rate, as the daemon's `session_changed` does (loadDebug.ts). */
  sessionChurn(options?: SessionChurnOptions): Promise<Record<string, unknown>>;
  /** Adds short tool calls (each its call, then its result) to its running turn (loadDebug.ts). */
  loadTools(options?: LoadToolsOptions): Promise<Record<string, unknown>>;
  /** Committed renders per component since the last call (perf.ts `renders`: `row:<id>`, `content:<id>`,
   * `mount:<id>`), then counts from zero; the first call turns measurement on (transcript bench PROBE=1). */
  renders(): Record<string, number>;
  /** Requests the page posted to the native host by method since the last call (native.ts), then counts from zero. */
  nativePosts(): Record<string, number>;
  /** Pastes a Retina screenshot into the composer and times each step until its chip shows (pasteProbe.ts). */
  pasteProbe(options?: PasteProbeOptions): Promise<Record<string, unknown>>;
};

const NO_AUTOMATION = { error: "the page has no automation host" };

const WARMUP_FRAMES = 30;

/** The open menu's rows: how many, how many show whole in the page, and whether it went past the window. */
function openMenuRows(
  popup = [...document.querySelectorAll<HTMLElement>("[role=menu],[role=listbox]")].at(-1) ?? null,
): Record<string, unknown> | null {
  if (!popup) return null;
  const rows = [...popup.querySelectorAll('[role^="menuitem"],[role=option]')];
  const frame = popup.getBoundingClientRect();
  const top = Math.max(0, frame.top);
  const bottom = Math.min(innerHeight, frame.bottom);
  const whole = rows.filter((row) => {
    const box = row.getBoundingClientRect();
    return box.height > 0 && box.top >= top - 0.5 && box.bottom <= bottom + 0.5;
  });
  const dialog = popup.closest<HTMLElement>("[role=dialog]");
  return {
    rows: rows.length,
    shown_in_page: whole.length,
    height: Math.round(frame.height),
    ...(dialog ? { dialog_height: Math.round(dialog.getBoundingClientRect().height) } : {}),
    // A Base UI menu marks its positioner; a list the page positions itself, itself (popupHost.ts).
    escaped: popup.hasAttribute("data-escaped") || (popup.parentElement?.hasAttribute("data-escaped") ?? false),
  };
}

function nextFrame(): Promise<number> {
  return new Promise((resolve) => requestAnimationFrame(resolve));
}

export function createAcpmuxDebug(
  host: {
    /// `fields`: the snapshot fields a fixture's rows need beside them (a waiting steer's `newestOwnSteer`).
    replaceRows(rows: AcpmuxRow[], fields?: SeedSnapshotFields): void;
    rowCount(): number;
    /// The shown transcript's row ids (loadDebug.ts `loadTick` tells the history from the new turn).
    rowIds?(): string[];
    sessionId?(): string | undefined;
    /// The pane's toasts (paneNotices `transient`).
    toast?(text: string): void;
    automation?: automation.AutomationHost;
  },
  wire: AcpWireLog = acpWire,
): AcpmuxDebug {
  let timestamps: number[] = [];
  /// The live presence the shared fixture replaced (`null`: the fixture is not shown).
  let beforeShared: ReturnType<typeof shownPresence.get> | null = null;
  let nominal = 1000 / 60;
  let running = false;
  let generation = 0;
  /** How far the last fling scrolled and the view it scrolled, in CSS pixels. */
  let geometry = { distance: 0, viewport: 0 };

  const flingStats = () => {
    if (timestamps.length < 2) return { running, frames: 0 };
    const perFrame = geometry.distance / (timestamps.length - 1);
    return {
      running,
      rows: host.rowCount(),
      ...frameStats(timestamps, nominal),
      distance_px: Math.round(geometry.distance),
      viewport_px: geometry.viewport,
      // The scroll per frame, in viewports: past what the transcript mounts ahead, frames blank.
      viewports_per_frame: geometry.viewport > 0 ? round2(perFrame / geometry.viewport) : 0,
    };
  };

  // The subagents fixture's steps share the time its step 0 began, so its rows keep their places.
  let subagentsAt: number | undefined;
  return {
    async seedRows(count = 5000, fixture, agents) {
      const {
        syntheticRows,
        workedResizeRows,
        workedTurnRows,
        workedTurnPageRows,
        incomingRows,
        linkRows,
        LINKED_GITHUB_PULL_REQUEST,
        selectionRows,
        mermaidRows,
        imageViewerRows,
        organizationRows,
        toolSummaryRows,
        SUBAGENT_TRAY_STEPS,
        subagentTrayRows,
        SHARED_PRESENCE,
        sharedRows,
        WAITING_STEERS_SNAPSHOT,
        waitingSteersRows,
        subagentReportRows,
        subagentReportLog,
        CAPPED_ID,
        goalSnapshot,
        imageRows,
      } = await import("./debugFixtures");
      const trayStep = (count: number) =>
        Number.isInteger(count) && count > 0 && count < SUBAGENT_TRAY_STEPS ? count : 0;
      const trayOrigin = (count: number) => {
        if (trayStep(count) === 0 || subagentsAt === undefined) subagentsAt = Date.now() - 60_000;
        return subagentsAt;
      };
      acpmuxPerf.enable();
      const rows =
        fixture === "subagents"
          ? subagentTrayRows(trayStep(count), trayOrigin(count), agents ?? 2)
          : fixture === "worked-resize"
            ? workedResizeRows(Math.max(3, Math.floor(count)))
            : fixture === "worked-turn" || fixture === "goal"
              ? workedTurnRows(Date.now() - 60_000)
              : fixture === "worked-turn-page"
                ? workedTurnPageRows(Date.now() - 60_000)
                : fixture === "incoming"
                  ? incomingRows(Date.now() - 120_000)
                  : fixture === "link" || fixture === "github-link"
                    ? linkRows(Date.now() - 30_000, fixture === "link" ? undefined : LINKED_GITHUB_PULL_REQUEST)
                    : fixture === "selection"
                      ? selectionRows(Date.now() - 60_000)
                      : fixture === "mermaid"
                        ? mermaidRows(Date.now() - 60_000)
                        : fixture === "image"
                          ? imageViewerRows(Date.now() - 60_000)
                          : fixture === "organization"
                            ? organizationRows(Date.now() - 120_000)
                            : fixture === "tool-summary"
                              ? toolSummaryRows(Date.now() - 60_000)
                              : fixture === "shared"
                                ? sharedRows(Date.now() - 1_020_000)
                                : fixture === "waiting-steers"
                                  ? waitingSteersRows(Date.now() - 90_000)
                                  : fixture === "subagent-report"
                                    ? subagentReportRows(Date.now() - 5_000_000)
                                    : fixture === "images"
                                      ? imageRows(Math.max(3, Math.floor(count)))
                                      : syntheticRows(
                                          Math.max(3, Math.floor(count)),
                                          fixture === "short" ? "short" : "mixed",
                                        );
      const start = performance.now();
      const committed = acpmuxPerf.nextCommit();
      host.replaceRows(
        rows,
        fixture === "waiting-steers"
          ? WAITING_STEERS_SNAPSHOT
          : fixture === "goal"
            ? goalSnapshot(Date.now())
            : undefined,
      );
      if (fixture === "subagent-report") {
        // The capped card's Show more reads its subagent's own records: on the showcase's mock
        // daemon only (`live` is unset on a real one), seeded into the chat the rows replaced.
        const { MockAcpmuxSocket } = await import("./mock");
        const sessionId = host.sessionId?.();
        if (sessionId) MockAcpmuxSocket.live?.seedSubagentLog(sessionId, CAPPED_ID, subagentReportLog());
      }
      if (fixture === "shared") {
        // The presence to restore on leaving: kept across uninterrupted repeat seeds of this chat,
        // taken again once live presence or a switch displaced the fixture. The fixture's own
        // faces over another chat are never a baseline.
        const now = shownPresence.get();
        const sessionId = host.sessionId?.();
        const showing = now?.presence === SHARED_PRESENCE;
        if (beforeShared === null || !showing || now?.sessionId !== sessionId) {
          beforeShared = showing ? undefined : now;
        }
        shownPresence.set(sessionId, SHARED_PRESENCE);
      } else if (beforeShared !== null) {
        // Leaving the shared fixture: its made-up faces go, and the live presence from before
        // comes back unless the chat's own acpmux has set a newer one since.
        if (shownPresence.get()?.presence === SHARED_PRESENCE) {
          shownPresence.set(beforeShared?.sessionId, beforeShared?.presence);
        }
        beforeShared = null;
      }
      const at = await committed;
      return { rows: rows.length, commit_ms: at === undefined ? null : round2(at - start) };
    },

    // Scrolls to the bottom, measures the idle frame interval (unless
    // `nominal_ms` is given), then scrolls linearly from the bottom to the
    // top over `seconds`, one step per animation frame.
    async startFling(seconds = 3, options = {}) {
      acpmuxPerf.enable();
      const scroller = document.querySelector<HTMLElement>(".acpmux-scroll");
      if (!scroller) return { error: "no transcript" };
      const requested = userScrollIntent(scroller).request();
      const run = ++generation;
      const duration = Math.max(0.1, seconds) * 1000;
      timestamps = [];
      running = true;
      acpmuxPerf.resetFrames();
      scroller.scrollTop = scroller.scrollHeight;
      const done = (async () => {
        const warmup: number[] = [];
        for (let frame = 0; frame < WARMUP_FRAMES; frame += 1) warmup.push(await nextFrame());
        if (run !== generation || !requested()) {
          // Cancellation during warm-up returns before the animation phase, so clear the
          // diagnostic flag here rather than leaving flingStats() stuck at running.
          if (run === generation) running = false;
          return;
        }
        nominal =
          options.nominal_ms && options.nominal_ms > 0
            ? options.nominal_ms
            : Math.max(1, median(warmup.slice(1).map((time, index) => time - warmup[index])));
        scroller.scrollTop = scroller.scrollHeight;
        const from = scroller.scrollTop;
        const cap = options.distance_px;
        const distance = cap !== undefined && cap > 0 ? Math.min(from, cap) : from;
        geometry = { distance, viewport: scroller.clientHeight };
        acpmuxPerf.resetFrames();
        await new Promise<void>((resolve) => {
          let start: number | undefined;
          const tick = (now: number) => {
            if (run !== generation || !requested()) return resolve();
            start ??= now;
            timestamps.push(now);
            const progress = Math.min(1, (now - start) / duration);
            scroller.scrollTop = from - distance * progress;
            announceScroll(scroller);
            acpmuxPerf.markFrame(
              now,
              isBlank(acpmuxPerf.mounted, scroller.scrollTop, scroller.clientHeight, scroller.scrollHeight),
            );
            if (progress < 1) requestAnimationFrame(tick);
            else resolve();
          };
          requestAnimationFrame(tick);
        });
        if (run === generation) running = false;
      })();
      if (options.wait) {
        await done;
        return flingStats();
      }
      return { started: true, rows: host.rowCount(), seconds: duration / 1000 };
    },

    flingStats,

    tickWatch,

    perfStats(options = {}) {
      acpmuxPerf.enable();
      return {
        running,
        ...acpmuxPerf.stats(options.raw === true),
        agent: acpmuxPerf.agentLatency(),
        start_state_shown: acpmuxPerf.startStateShown() ?? null,
        start_state_trail: acpmuxPerf.startStateTrail(),
        launch: { ...acpmuxPerf.launchTimeline(), ...copyTimeline() },
      };
    },

    agentLatency() {
      return acpmuxPerf.agentLatency();
    },

    typingStats() {
      acpmuxPerf.enable();
      // With what the keys asked of the app since the reset (native.ts).
      const prompt = document.querySelector<HTMLElement>(
        '.acpmux-composer-prompt[contenteditable="true"], .acpmux-composer-prompt [contenteditable="true"]',
      );
      return {
        ...typingSummary(acpmuxPerf.typing),
        composer_text: prompt?.textContent ?? null,
        epoch_clock_error_ms: Date.now() - (performance.timeOrigin + performance.now()),
        native_posts: takeNativePosts(),
      };
    },

    typingKeys() {
      return acpmuxPerf.typing.length;
    },

    async resetTyping(draft = 0) {
      acpmuxPerf.enable();
      let chars: number | undefined;
      const wanted = Math.max(0, Math.min(100_000, Math.floor(Number(draft) || 0)));
      if (wanted > 0) {
        const prompt = document.querySelector<HTMLElement>(
          '.acpmux-composer-prompt[contenteditable="true"], .acpmux-composer-prompt [contenteditable="true"]',
        );
        if (!prompt) return { error: "no prompt" };
        if (!focusRoute(prompt, "system", "debug reset_typing fills the prompt's draft"))
          return { error: "focus refused" };
        const range = document.createRange();
        range.selectNodeContents(prompt);
        range.collapse(false);
        const selection = window.getSelection();
        selection?.removeAllRanges();
        selection?.addRange(range);
        const words = "the quick brown fox jumps over the lazy dog ";
        document.execCommand("insertText", false, words.repeat(Math.ceil(wanted / words.length)).slice(0, wanted));
        await nextFrame();
        await nextFrame();
        chars = prompt.textContent?.length ?? 0;
      }
      acpmuxPerf.typing.length = 0;
      takeNativePosts();
      return chars === undefined ? { keys: 0 } : { keys: 0, chars };
    },

    // Not a measurement, so it leaves acpmuxPerf off.
    async openMenu(label) {
      // "/" or "@query" types into the prompt, as key presses do: the commands list or the file
      // list opens (the file list once its results arrive).
      if (label.startsWith("/") || label.startsWith("@")) {
        const prompt = document.querySelector<HTMLElement>(
          ".acpmux-composer-prompt[contenteditable='true'], .acpmux-composer-prompt [contenteditable='true']",
        );
        if (!prompt) return { error: "no prompt" };
        prompt.focus();
        document.execCommand("insertText", false, label);
        const id = label.startsWith("/") ? "acpmux-slash-menu" : "acpmux-mention-menu";
        for (let frame = 0; frame < 300; frame += 1) {
          if (document.querySelector(`#${id} [role=option]`)) break;
          await nextFrame();
        }
        for (let frame = 0; frame < 4; frame += 1) await nextFrame();
        return { opened: label, menu: openMenuRows(document.getElementById(id)) };
      }
      if (!openPicker(label)) return { error: `no menu labelled ${JSON.stringify(label)}`, menus: pickerLabels() };
      await nextFrame();
      await nextFrame();
      const button = [...document.querySelectorAll<HTMLElement>("button[data-menu]")].find(
        (node) => node.dataset.menu === label,
      );
      // The menu may hand its rows to the window's host a frame after it shows (popupHost.ts).
      await nextFrame();
      await nextFrame();
      return {
        opened: label,
        open: button?.getAttribute("aria-expanded") === "true",
        menu: openMenuRows(),
      };
    },

    acpLog(options = {}) {
      const entries = wire.entries();
      const limit = options.limit && options.limit > 0 ? Math.floor(options.limit) : entries.length;
      return { stats: wire.stats(), entries: entries.slice(-limit) };
    },

    acpLogExport() {
      return wire.exportJsonl({ sessionId: host.sessionId?.() });
    },

    selectText(selector, from, to) {
      const element = document.querySelector(selector);
      if (!element) return { selected: false, error: `nothing matches ${selector}` };
      const walker = document.createTreeWalker(element, NodeFilter.SHOW_TEXT);
      const range = document.createRange();
      let seen = 0;
      let started = false;
      for (let node = walker.nextNode() as Text | null; node; node = walker.nextNode() as Text | null) {
        const length = node.data.length;
        if (!started && from <= seen + length) {
          range.setStart(node, Math.max(0, from - seen));
          started = true;
        }
        if (started && to <= seen + length) {
          range.setEnd(node, Math.max(0, to - seen));
          break;
        }
        seen += length;
      }
      if (!started) return { selected: false, error: "from is past the element's text" };
      const selection = document.getSelection();
      selection?.removeAllRanges();
      selection?.addRange(range);
      document.dispatchEvent(new PointerEvent("pointerup", { bubbles: true }));
      return { selected: true, text: selection?.toString() ?? "" };
    },

    toast(text) {
      // No text is no toast: a capture that sent none drew an empty toast and read it back as `shown`.
      if (typeof text !== "string" || !text.trim()) return { shown: false, text: "", error: "toast needs text" };
      host.toast?.(text);
      return { shown: host.toast != null, text };
    },

    wantAllSessions() {
      wantAllSessions();
    },

    chatState() {
      return host.automation
        ? {
            ...automation.automationState(host.automation),
            follow: followTrace.snapshot(),
            // The summary card as drawn (summary/SummaryCard.tsx), and the subagent this pane shows.
            summaryCard: summaryCardState(),
            // The prompts as drawn, top first: who sent each, its bubble, and the collapsed view line.
            userBubbles: userBubblesState(),
            // The queued prompts as drawn: each row's text, its image ids and each thumbnail's state.
            queued: queuedRowsState(),
            // A subagent's view draws its close and Resume in the corner (subagents/SubagentViewCorner.tsx).
            subagentCorner: document.querySelector(".cv-subagent-corner") !== null,
            // The composer's chips as drawn (model, effort, access), keyed by their menu label.
            composer: composerChips(),
            // Where the composer's controls are drawn: a mode or place switch moves none of them.
            composerFrames: composerFrames(),
            // What the access chip decided its face from on its last render (chipProbe.ts).
            composerInputs: chipProbe.last,
            // What decides whether the run row is offered now.
            runPlace: host.automation.compose?.runPlace?.() ?? null,
            // The composer's attachment tiles as drawn: loading (with its upload's percent), failed (why) or staged.
            attachments: composerAttachmentsState(),
            // The Cloud auth state consumed by EnvironmentPicker; undefined is the fresh-home
            // absent/unknown state that still offers the sign-in action.
            cloudSignedIn: cloudSignedInForDebug(),
            focused: document.hasFocus(),
            // The transcript's scroll offset and height in CSS pixels (null with no transcript drawn): a swap
            // to another tab and back reads the same offset (scripts/cmux-next/media/tours/terminal-chat-swap.json).
            ...transcriptScroll(),
          }
        : NO_AUTOMATION;
    },
    async sendPrompt(text) {
      return host.automation ? automation.sendPrompt(host.automation, String(text ?? "")) : NO_AUTOMATION;
    },
    async newChat(harness, cwd) {
      return host.automation ? automation.newChat(host.automation, harness, cwd) : NO_AUTOMATION;
    },
    pickFolder(cwd) {
      return host.automation ? automation.pickFolder(host.automation, String(cwd ?? "")) : NO_AUTOMATION;
    },
    async composeSend(text) {
      return host.automation ? automation.composeSend(host.automation, String(text ?? "")) : NO_AUTOMATION;
    },
    runMode(mode) {
      return host.automation ? automation.runMode(host.automation, mode || undefined) : NO_AUTOMATION;
    },
    selectSession(sessionId) {
      return host.automation ? automation.selectSession(host.automation, String(sessionId ?? "")) : NO_AUTOMATION;
    },
    async answerPermission(options = {}) {
      return host.automation ? automation.answerPermission(host.automation, options) : NO_AUTOMATION;
    },
    openChanges() {
      return host.automation ? automation.openChanges(host.automation) : NO_AUTOMATION;
    },
    async setModel(model, effort) {
      return host.automation
        ? automation.setModel(host.automation, String(model ?? ""), effort || undefined)
        : NO_AUTOMATION;
    },
    models() {
      return host.automation ? automation.models(host.automation) : NO_AUTOMATION;
    },
    layoutWatch(options = {}) {
      return layoutWatch(options);
    },

    async pasteProbe(options = {}) {
      const { pasteProbe } = await import("./pasteProbe");
      return pasteProbe(options);
    },
    async idleProbe(options = {}) {
      const { idleProbe } = await import("./idleProbe");
      return idleProbe(options);
    },
    async stream(options = {}) {
      const { runStream } = await import("./streamDebug");
      return runStream(host.replaceRows, options);
    },
    async loadSeed(turns = 5000, options = {}) {
      const automationHost = host.automation;
      if (!automationHost) return NO_AUTOMATION;
      const { loadSeed } = await import("./loadDebug");
      return loadSeed(
        { selectSession: automationHost.selectSession, rowCount: host.rowCount, rowIds: host.rowIds },
        turns,
        options,
      );
    },
    async loadRun(options = {}) {
      const { loadRun } = await import("./loadDebug");
      return loadRun({ sessionId: () => host.sessionId?.(), rowCount: host.rowCount }, options);
    },
    async loadStreamStart(options = {}) {
      const { startLoadStream } = await import("./loadDebug");
      return startLoadStream(host.sessionId?.(), options);
    },
    async loadStreamDone() {
      const { loadStreamDone } = await import("./loadDebug");
      return loadStreamDone();
    },
    async typingLoad(options = {}) {
      const { typingLoad } = await import("./typingLoadDebug");
      return typingLoad(host.sessionId?.(), options);
    },
    async loadTick(options = {}) {
      const { loadTick } = await import("./loadDebug");
      return loadTick({ sessionId: () => host.sessionId?.(), rowIds: () => host.rowIds?.() ?? [] }, options);
    },
    async sessionChurn(options = {}) {
      const { sessionChurn } = await import("./loadDebug");
      return sessionChurn(options);
    },
    async loadTools(options = {}) {
      const { loadTools } = await import("./loadDebug");
      return loadTools({ sessionId: () => host.sessionId?.(), rowCount: host.rowCount }, options);
    },
    renders() {
      acpmuxPerf.enable();
      const out = Object.fromEntries(acpmuxPerf.renders);
      acpmuxPerf.resetRenders();
      return out;
    },
    nativePosts() {
      return takeNativePosts();
    },
  };
}

/// The transcript's `.acpmux-scroll` offset and scroll height, rounded to CSS pixels; null with none drawn.
function transcriptScroll() {
  const scroller = document.querySelector<HTMLElement>(".acpmux-scroll");
  return {
    scrollTop: scroller ? Math.round(scroller.scrollTop) : null,
    scrollHeight: scroller ? Math.round(scroller.scrollHeight) : null,
  };
}

/// The prompts as drawn, top first: who it is from (the "Sent from <Chief>" label, or a person's author
/// chip, "Sam (guest)"), the collapsed view line and the bubble.
function userBubblesState() {
  return [...document.querySelectorAll<HTMLElement>(".cv-user")].slice(0, 8).map((row) => ({
    from: (row.querySelector(".cv-user__from") ?? row.querySelector(".cv-author__name"))?.textContent ?? null,
    context: row.querySelector(".cv-user__context summary")?.textContent ?? null,
    text: (row.querySelector(".cv-user__bubble")?.textContent ?? "").slice(0, 400),
    top: Math.round(row.getBoundingClientRect().top),
  }));
}

/// The summary card's rows as drawn: each subagent's name and status, or null with no card.
function summaryCardState() {
  const card = document.querySelector(".acpmux-summary-card");
  if (!card) return null;
  return {
    collapsed: card.hasAttribute("data-collapsed"),
    agents: [...card.querySelectorAll<HTMLElement>(".acpmux-summary-agent")].map((row) => ({
      name: row.querySelector(".acpmux-summary-agent__name")?.textContent ?? "",
      status: row.dataset.status ?? "",
      current: row.getAttribute("aria-current") === "true",
    })),
  };
}

/// When this document drew the chat's saved copy and when the live page took over from it, on the wall clock
/// (`perf_stats` `launch`, beside the page's launch marks): the relaunch bench's `copyPainted` and `copySwapped`.
function copyTimeline(): Record<string, number> {
  const times = chatSnapshotTimes();
  if (!times || !Number.isFinite(performance.timeOrigin)) return {};
  const out: Record<string, number> = { copyPainted_epoch_ms: Math.round(performance.timeOrigin + times.painted_ms) };
  if (times.swapped_ms !== null) out.copySwapped_epoch_ms = Math.round(performance.timeOrigin + times.swapped_ms);
  return out;
}
