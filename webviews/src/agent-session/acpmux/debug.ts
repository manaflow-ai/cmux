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
import { onboardingPrompt } from "./onboardingPrompt";
import type { OnboardingReplayScenario } from "./onboardingReplay";

// `window.cmuxAcpmuxDebug`, called by the DEBUG `debug.agent_pane` socket method. The first
// measurement call enables acpmuxPerf; until then it costs nothing. `acpLog`/`acpLogExport`
// read the always-kept ACP wire log (wire.ts).

/// `distance_px` caps the fling's travel from the bottom (default: to the top of what is loaded). Chats of
/// different lengths then fling at the same speed; otherwise frames would measure speed, not the chat.
export type FlingOptions = { nominal_ms?: number; wait?: boolean; distance_px?: number };

export type AcpmuxDebug = {
  /// Replaces the transcript with `count` synthetic rows, or a named `fixture`: "worked-turn" (workedTurn.ts),
  /// "incoming" (incomingFixture.ts), "link" (linkFixture.ts), "organization" (organizationFixture.ts),
  /// "tool-summary" (toolSummaryFixture.ts), "shared" (multiplayer/sharedFixture.ts), "subagents" (step `count`
  /// 0-5, else 0; subagentsFixture.ts), "waiting-steers" (waitingSteersFixture.ts), "goal" (goalFixture.ts),
  /// "subagent-report" (subagentReportFixture.ts), "mermaid" (mermaidFixture.ts), "image" (imageFixture.ts),
  /// or "images" (prompts each carrying a screenshot; imagesFixture.ts).
  seedRows(count?: number, fixture?: string, agents?: number): Promise<Record<string, unknown>>;
  startFling(seconds?: number, options?: FlingOptions): Promise<Record<string, unknown>>;
  flingStats(): Record<string, unknown>;
  perfStats(options?: { raw?: boolean }): Record<string, unknown>;
  /// The transcript's frames while real wheel input scrolls it (tickWatch.ts): starts a watch; with `stop`
  /// ends it and returns frames, work, wheel events and the page's own offset writes.
  tickWatch(options?: { stop?: boolean; nominal_ms?: number }): Record<string, unknown>;
  agentLatency(): Record<string, unknown>;
  typingStats(): Record<string, unknown>;
  /// Typing samples held now (no copy), so a bench can wait for its last key's sample.
  typingKeys(): number;
  /** Clears the typing samples; with `draft` N, first types N characters at the prompt's end so keys
   * measure a long prompt (`chars` is what it then holds). */
  resetTyping(draft?: number): Promise<Record<string, unknown>>;
  /// Opens the composer menu labelled `label`; resolves once painted.
  openMenu(label: string): Promise<Record<string, unknown>>;
  acpLog(options?: { limit?: number }): Record<string, unknown>;
  /** The wire log as JSON Lines. */
  acpLogExport(): string;
  /** Shows `text` as a pane toast, as a refusal or click feedback does (captures drive toasts with it). */
  toast(text: string): Record<string, unknown>;
  /** Selects characters `from` to `to` of the first `selector` match's text, then ends it with pointerup as a
   * drag does, so the selection and Reply chip show (no drag reaches a Chromium page in a capture slot). */
  selectText(selector: string, from: number, to: number): Record<string, unknown>;
  /** Has the pane read every chat, as the composer's @ chat search asks (sessionPages.ts `wantAllSessions`). */
  wantAllSessions(): void;
  /** Automation (automation.ts): readable chat state and drivable verbs. */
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
  /** What moved on the page after first content, watched for `ms` (layoutWatch.ts). */
  layoutWatch(options?: LayoutWatchOptions): Promise<Record<string, unknown>>;
  /** What the page asks for while idle, by call site, over `ms` (idleProbe.ts). */
  idleProbe(options?: IdleProbeOptions): Promise<Record<string, unknown>>;
  /** Streams a scripted reply into a long synthetic transcript; reports frames (streamDebug.ts). */
  stream(options?: StreamOptions): Promise<Record<string, unknown>>;
  /** Opens a mock session of `turns` heavy (or `light`: two rows, opened whole) turns with `queued` prompts
   * waiting, through the real client (loadDebug.ts). */
  loadSeed(turns?: number, options?: { light?: boolean; queued?: number }): Promise<Record<string, unknown>>;
  /** Streams a turn at full speed into it while scrolling; reports every frame (loadDebug.ts). */
  loadRun(options?: LoadRunOptions): Promise<Record<string, unknown>>;
  /** Starts a reply streaming into the open load session and returns at once, scroll left to the caller
   * (transcript-scroll-roundtrip.bench.ts STREAM=1); `loadStreamDone` resolves with counts (loadDebug.ts). */
  loadStreamStart(options?: LoadStreamStartOptions): Promise<Record<string, unknown>>;
  loadStreamDone(): Promise<Record<string, unknown>>;
  typingLoad(options?: TypingLoadOptions): Promise<Record<string, unknown>>;
  /** Scrolls while a tool call runs and another chat changes; counts row renders (loadDebug.ts). */
  loadTick(options?: LoadTickOptions): Promise<Record<string, unknown>>;
  /** Changes listed sessions at a steady rate, as the daemon's `session_changed` does (loadDebug.ts). */
  sessionChurn(options?: SessionChurnOptions): Promise<Record<string, unknown>>;
  /** Adds short tool calls (call, then result) to the running turn (loadDebug.ts). */
  loadTools(options?: LoadToolsOptions): Promise<Record<string, unknown>>;
  /** Committed renders per component since the last call (perf.ts `renders`: `row:<id>`, `content:<id>`,
   * `mount:<id>`), then resets; the first call enables measurement (transcript bench PROBE=1). */
  renders(): Record<string, number>;
  /** Requests posted to the native host by method since the last call (native.ts), then resets. */
  nativePosts(): Record<string, number>;
  /** Pastes a Retina screenshot into the composer and times each step until its chip shows (pasteProbe.ts). */
  pasteProbe(options?: PasteProbeOptions): Promise<Record<string, unknown>>;
  onboardingPrompt: typeof onboardingPrompt;
  onboardingReplay(scenario?: OnboardingReplayScenario): Promise<Record<string, unknown>>;
};

const NO_AUTOMATION = { error: "the page has no automation host" };

const WARMUP_FRAMES = 30;

/** The open menu's rows: count, how many show whole in the page, and whether it overflowed the window. */
function openMenuRows(
  popup = [...document.querySelectorAll<HTMLElement>("[role=menu],[role=listbox]")].at(-1) ?? null,
): Record<string, unknown> | null {
  if (!popup) return null;
  const rows = popup.querySelectorAll('[role^="menuitem"],[role=option]');
  const frame = popup.getBoundingClientRect();
  const top = Math.max(0, frame.top);
  const bottom = Math.min(innerHeight, frame.bottom);
  let shownInPage = 0;
  for (let i = 0; i < rows.length; i += 1) {
    const box = rows[i]!.getBoundingClientRect();
    if (box.height > 0 && box.top >= top - 0.5 && box.bottom <= bottom + 0.5) shownInPage += 1;
  }
  const dialog = popup.closest<HTMLElement>("[role=dialog]");
  return {
    rows: rows.length,
    shown_in_page: shownInPage,
    height: Math.round(frame.height),
    ...(dialog ? { dialog_height: Math.round(dialog.getBoundingClientRect().height) } : {}),
    // A Base UI menu marks its positioner; a self-positioned list doesn't (popupHost.ts).
    escaped: popup.hasAttribute("data-escaped") || (popup.parentElement?.hasAttribute("data-escaped") ?? false),
  };
}

function nextFrame(): Promise<number> {
  return new Promise((resolve) => requestAnimationFrame(resolve));
}

export function createAcpmuxDebug(
  host: {
    /// `fields`: snapshot fields a fixture's rows need (a waiting steer's `newestOwnSteer`).
    replaceRows(rows: AcpmuxRow[], fields?: SeedSnapshotFields): void;
    rowCount(): number;
    /// Shown transcript row ids (loadDebug.ts `loadTick` separates history from the new turn).
    rowIds?(): string[];
    /// Places the virtualized transcript cleanly through TanStack (`null` jumps to live edge and engages following).
    placeTranscript?(rowId: string | null): boolean;
    sessionId?(): string | undefined;
    /// The pane's toasts (paneNotices `transient`).
    toast?(text: string): void;
    automation?: automation.AutomationHost;
  },
  wire: AcpWireLog = acpWire,
): AcpmuxDebug {
  let timestamps: number[] = [];
  /// The live presence the shared fixture replaced (`null`: fixture not shown).
  let beforeShared: ReturnType<typeof shownPresence.get> | null = null;
  let nominal = 1000 / 60;
  let running = false;
  let generation = 0;
  /** The last fling's distance and viewport, in CSS pixels. */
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
      // Scroll per frame in viewports: beyond what the transcript mounts ahead, frames blank.
      viewports_per_frame: geometry.viewport > 0 ? round2(perFrame / geometry.viewport) : 0,
    };
  };

  // Subagents fixture steps share step 0's start time so rows keep their places.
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
        videoRows,
        annotationRows,
      } = await import("./debugFixtures");
      const sessionId = host.sessionId?.();
      const trayStep = (count: number) =>
        Number.isInteger(count) && count > 0 && count < SUBAGENT_TRAY_STEPS ? count : 0;
      const trayOrigin = (count: number) => {
        if (trayStep(count) === 0 || subagentsAt === undefined) subagentsAt = Date.now() - 60_000;
        return subagentsAt;
      };
      acpmuxPerf.enable();
      const rows =
        fixture === "annotations-numbered" || fixture === "annotations-reset" || fixture === "annotation-single-hover"
          ? annotationRows(fixture, Date.now() - 60_000, sessionId)
          : fixture === "subagents"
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
                                        : fixture === "video"
                                          ? videoRows(Date.now() - 60_000)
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
        // The capped card's Show more reads the subagent's own records: showcase mock daemon only
        // (`live` unset on a real one), seeded into the chat the rows replaced.
        const { MockAcpmuxSocket } = await import("./mock");
        const sessionId = host.sessionId?.();
        if (sessionId) MockAcpmuxSocket.live?.seedSubagentLog(sessionId, CAPPED_ID, subagentReportLog());
      }
      if (fixture === "shared") {
        // The presence to restore on leaving: kept across uninterrupted repeat seeds of this chat, retaken after
        // live presence or a switch displaced the fixture. The fixture's faces over another chat are never a baseline.
        const now = shownPresence.get();
        const sessionId = host.sessionId?.();
        const showing = now?.presence === SHARED_PRESENCE;
        if (beforeShared === null || !showing || now?.sessionId !== sessionId) {
          beforeShared = showing ? undefined : now;
        }
        shownPresence.set(sessionId, SHARED_PRESENCE);
      } else if (beforeShared !== null) {
        // Leaving the shared fixture: its faces go; the prior live presence returns unless the chat's acpmux
        // has since set a newer one.
        if (shownPresence.get()?.presence === SHARED_PRESENCE) {
          shownPresence.set(beforeShared?.sessionId, beforeShared?.presence);
        }
        beforeShared = null;
      }
      const at = await committed;
      return { rows: rows.length, commit_ms: at === undefined ? null : round2(at - start) };
    },

    // Scrolls to the bottom, measures idle frame interval (unless `nominal_ms` is given), then scrolls
    // linearly to the top over `seconds`, one step per frame.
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
          // Cancelling during warm-up returns before animation; clear the flag so flingStats() isn't stuck running.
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
      // "/" or "@query" types into the prompt as key presses do, opening the commands or file list
      // (file list once results arrive).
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
      let button: HTMLElement | undefined;
      const menuButtons = document.querySelectorAll<HTMLElement>("button[data-menu]");
      for (let i = 0; i < menuButtons.length; i += 1) {
        if (menuButtons[i]!.dataset.menu === label) {
          button = menuButtons[i]!;
          break;
        }
      }
      // The menu may hand rows to the window's host a frame after showing (popupHost.ts).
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
      // No text, no toast: an empty toast used to read back as `shown`.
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
            // The summary card as drawn (summary/SummaryCard.tsx), and this pane's subagent.
            summaryCard: summaryCardState(),
            // Prompts as drawn, top first: sender, bubble, collapsed view line.
            userBubbles: userBubblesState(),
            // Queued prompts as drawn: row text, image ids, thumbnail states.
            queued: queuedRowsState(),
            // A subagent view draws close and Resume in the corner (subagents/SubagentViewCorner.tsx).
            subagentCorner: document.querySelector(".cv-subagent-corner") !== null,
            // Composer chips as drawn (model, effort, access), keyed by menu label.
            composer: composerChips(),
            // Where the composer's controls are drawn: a mode or place switch moves none.
            composerFrames: composerFrames(),
            // What the access chip based its face on at its last render (chipProbe.ts).
            composerInputs: chipProbe.last,
            // What decides whether the run row is offered now.
            runPlace: host.automation.compose?.runPlace?.() ?? null,
            // Composer attachment tiles as drawn: loading (upload percent), failed (why) or staged.
            attachments: composerAttachmentsState(),
            // Cloud auth state used by EnvironmentPicker; undefined is the fresh-home
            // absent/unknown state that still offers sign-in.
            cloudSignedIn: cloudSignedInForDebug(),
            focused: document.hasFocus(),
            // Transcript scroll offset and height in CSS px (null with no transcript): swapping tabs and back
            // reads the same offset (scripts/cmux-next/media/tours/terminal-chat-swap.json).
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
    nativePosts: takeNativePosts,
    onboardingPrompt,
    async onboardingReplay(scenario) {
      const { startOnboardingReplay } = await import("./onboardingReplay");
      return startOnboardingReplay((rows, fields) => host.replaceRows(rows, fields), scenario, host.placeTranscript);
    },
  };
}

/// The `.acpmux-scroll` offset and scroll height in rounded CSS px; null if none drawn.
function transcriptScroll() {
  const scroller = document.querySelector<HTMLElement>(".acpmux-scroll");
  return {
    scrollTop: scroller ? Math.round(scroller.scrollTop) : null,
    scrollHeight: scroller ? Math.round(scroller.scrollHeight) : null,
  };
}

/// Prompts as drawn, top first: sender ("Sent from <Chief>" label or author chip, "Sam (guest)"),
/// collapsed view line and bubble.
function userBubblesState() {
  const nodes = document.querySelectorAll<HTMLElement>(".cv-user");
  const limit = Math.min(nodes.length, 8);
  const out: { from: string | null; context: string | null; text: string; top: number }[] = [];
  for (let i = 0; i < limit; i += 1) {
    const row = nodes[i]!;
    out.push({
      from: (row.querySelector(".cv-user__from") ?? row.querySelector(".cv-author__name"))?.textContent ?? null,
      context: row.querySelector(".cv-user__context summary")?.textContent ?? null,
      text: (row.querySelector(".cv-user__bubble")?.textContent ?? "").slice(0, 400),
      top: Math.round(row.getBoundingClientRect().top),
    });
  }
  return out;
}

/// Summary card rows as drawn: each subagent's name and status; null with no card.
function summaryCardState() {
  const card = document.querySelector(".acpmux-summary-card");
  if (!card) return null;
  const rows = card.querySelectorAll<HTMLElement>(".acpmux-summary-agent");
  const agents: { name: string; status: string; current: boolean }[] = [];
  for (let i = 0; i < rows.length; i += 1) {
    const row = rows[i]!;
    agents.push({
      name: row.querySelector(".acpmux-summary-agent__name")?.textContent ?? "",
      status: row.dataset.status ?? "",
      current: row.getAttribute("aria-current") === "true",
    });
  }
  return {
    collapsed: card.hasAttribute("data-collapsed"),
    agents,
  };
}

/// Wall-clock times when this document drew the chat's saved copy and when the live page took over
/// (`perf_stats` `launch`): the relaunch bench's `copyPainted` and `copySwapped`.
function copyTimeline(): Record<string, number> {
  const times = chatSnapshotTimes();
  if (!times || !Number.isFinite(performance.timeOrigin)) return {};
  const out: Record<string, number> = { copyPainted_epoch_ms: Math.round(performance.timeOrigin + times.painted_ms) };
  if (times.swapped_ms !== null) out.copySwapped_epoch_ms = Math.round(performance.timeOrigin + times.swapped_ms);
  return out;
}
