// Sped-up scripted conversation replay for cmux's immersive onboarding tour.
// Drives the real Agent Chat transcript via `replaceRows(rows, fields)` with `isWorking: true`
// while the agent thinks and runs tools so cmux's REAL thinking shimmer, live in-flight tool
// lines, inline diffs, and streaming Markdown response animate 1:1 with zero fabricated UI.
import { onboardingPrompt, onboardingPromptText } from "./onboardingPrompt";
import { MOTION_MS, MOTION_SETTLE } from "../../motion/scale.generated";
import { SINCE_DIVIDER, type AcpmuxActivity, type AcpmuxRow } from "./model";
import { observeElementResize } from "../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import { noteUnreadCount, noteUnreadMounted, noteUnreadNews, noteUnreadSide } from "./conversation/unreadState";
import type { SeedSnapshotFields } from "./waitingSteersFixture";

export type OnboardingReplayScenario =
  | "webapp"
  | "webapp-blank"
  | "webapp-ready"
  | "webapp-scrub"
  | "webapp-splash"
  | "webapp-cu-prepare"
  | "webapp-cu-typing"
  | "webapp-cu-done"
  | "webapp-calc-prepare"
  | "webapp-calc-done"
  | "api";

type ComposerFieldHandle = {
  focus(): void;
  reset(markdown?: string): void;
  insertTyped(text: string): void;
  type(markdown: string): boolean;
};

type OnbWindow = Window & {
  __cmuxOnbBeat1Done?: boolean;
  __cmuxOnbFocusNewMessage?: () => boolean;
  __cmuxOnbScrubBeat1?: (ms: number) => boolean;
  __cmuxOnbComposerType?: (ch: string) => boolean;
  __cmuxOnbComposerPickMention?: () => boolean;
  __cmuxOnbComposerSend?: () => boolean;
  __cmuxOnbComposerClear?: () => boolean;
};

const THEME_BEFORE = `:root {
  --surface: #ffffff;
  --text-primary: #111318;
  --border-subtle: rgba(0, 0, 0, 0.08);
}
`;

const THEME_AFTER = `:root {
  --surface: #ffffff;
  --text-primary: #111318;
  --border-subtle: rgba(0, 0, 0, 0.08);
}

@media (prefers-color-scheme: dark) {
  :root {
    --surface: #0d0f14;
    --text-primary: #f4f6fa;
    --border-subtle: #242834;
  }
}
`;

const HEADER_BEFORE = `export function Header({ title }: { title: string }) {
  return (
    <header className="app-header">
      <h1>{title}</h1>
    </header>
  );
}
`;

const HEADER_AFTER = `export function Header({ title, theme }: { title: string; theme: "light" | "dark" }) {
  return (
    <header className="app-header" data-theme={theme}>
      <h1>{title}</h1>
      <ThemeIndicator mode={theme} />
    </header>
  );
}
`;

const WEBAPP_SUMMARY = [
  "Added dark mode support across the dashboard:\n\n",
  "- Defined `--surface`, `--text-primary`, and `--border-subtle` tokens in `src/styles/theme.css`\n",
  "- Wired `prefers-color-scheme: dark` and live theme switching in `src/components/Header.tsx`\n",
  "- Verified **18/18 tests passing** via `bun test`\n\n",
  "Ready to inspect contrast and interactive states in the live browser.",
].join("");

const activeCancels = new Map<string, () => void>();
let guardInstalled = false;

/** Enables safe interactive inspection during onboarding Beat 1 ("Watch your agent work."):
 *  - Allows smooth scrolling across the transcript and expanded diffs.
 *  - Allows clicking "Worked for 3s" (`.cv-worked`), Edited-files caret (`.acpmux-edited-head` /
 *    `.acpmux-edited-toggle`), and nested thinking/tool/diff disclosures.
 *  - Hides Undo (`.acpmux-edited-undo`) and external diff open links (`.acpmux-edited-open`).
 *  - Preserves native hover states on Copy, Timeline, Sound, and More (`...`) while blocking
 *    clicks on action buttons, links, and composer controls. */
function installOnboardingInteractionGuard() {
  if (typeof document === "undefined") return;
  document.documentElement.dataset.onboardingDemo = "true";
  if (!document.getElementById("cmux-onboarding-demo-style")) {
    const style = document.createElement("style");
    style.id = "cmux-onboarding-demo-style";
    style.textContent = `
      html[data-onboarding-demo="true"] .acpmux-edited-undo,
      html[data-onboarding-demo="true"] .acpmux-edited-open,
      html[data-onboarding-demo="true"] cmux-live-note,
      html[data-onboarding-demo="true"] .cv-user__actions,
      html[data-onboarding-demo="true"] .cv-user__time,
      html[data-onboarding-demo="true"] .cv-turn-time {
        display: none !important;
      }
      html[data-onboarding-splash-scale="true"] .acpmux-scroll {
        font-size: 11.5px;
        line-height: 1.4;
      }
      html[data-onboarding-splash-scale="true"] .acpmux-dock {
        zoom: 0.84;
      }
      html[data-onboarding-splash-scale="true"] .acpmux-minimap,
      html[data-onboarding-splash-scale="true"] .acpmux-chat-minimap,
      html[data-onboarding-splash-scale="true"] .cv-actions,
      html[data-onboarding-splash-scale="true"] .cv-turn-actions {
        display: none !important;
      }
      html[data-onboarding-demo="true"]:not([data-onboarding-cu-typing="true"]) .acpmux-composer,
      html[data-onboarding-demo="true"]:not([data-onboarding-cu-typing="true"]) .acpmux-composer * {
        caret-color: transparent !important;
      }
      @keyframes onbContentFadeIn {
        from {
          opacity: 0;
        }
        to {
          opacity: 1;
        }
      }
      html[data-onboarding-demo="true"] .acpmux-newtab,
      html[data-onboarding-demo="true"] .nt-location,
      html[data-onboarding-demo="true"] .nt-composer,
      html[data-onboarding-demo="true"] .acpmux-dock {
        transition: opacity 220ms ${MOTION_SETTLE}, transform ${MOTION_MS.large}ms ${MOTION_SETTLE}; /* motion-allow: approved immersive onboarding choreography */
      }
      html[data-onboarding-losing-composer="true"] .acpmux-newtab,
      html[data-onboarding-losing-composer="true"] .nt-location,
      html[data-onboarding-losing-composer="true"] .nt-composer,
      html[data-onboarding-losing-composer="true"] .acpmux-dock {
        opacity: 0 !important;
        transform: translate3d(0, 8px, 0) scale(0.985) !important;
      }
      /* Keep TanStack Virtual row articles untransformed and unscaled so composited live-line
         translateY placement and getBoundingClientRect() height measurements stay exact. */
      html[data-onboarding-demo="true"] #acpmux-row-onb-web-user {
        transition: opacity 380ms ${MOTION_SETTLE}; /* motion-allow: approved immersive onboarding choreography */
      }
      html[data-onboarding-demo="true"] #acpmux-row-onb-web-user .cv-user__bubble {
        transition: transform 420ms ${MOTION_SETTLE}; /* motion-allow: approved immersive onboarding choreography */
      }
      html[data-onboarding-prestage="true"] #acpmux-row-onb-web-user {
        opacity: 0 !important;
        transition: none !important;
      }
      html[data-onboarding-prestage="true"] #acpmux-row-onb-web-user .cv-user__bubble {
        transform: translate3d(0, 12px, 0) !important;
        transition: none !important;
      }
      html[data-onboarding-prestage="true"] .acpmux-dock {
        opacity: 0 !important;
        transform: translate3d(0, 10px, 0) !important;
        transition: none !important;
      }
      html[data-onboarding-demo="true"] .acpmux-edited-section {
        animation: onbContentFadeIn 240ms ${MOTION_SETTLE} backwards; /* motion-allow: approved immersive onboarding choreography */
      }
    `;
    document.head.appendChild(style);
  }
  if (guardInstalled) return;
  guardInstalled = true;

  const isAllowedInspectionTarget = (el: Element | null): boolean => {
    if (!el) return false;
    if (el.closest(".acpmux-edited-undo, .acpmux-edited-open, .cv-card-copy")) return false;
    // Allow "Worked for 3s", folded tool-run summary ("Edited 2 files, ran a command, and performed 1 other action"),
    // Edited-files header/caret, and every nested thinking/tool/diff disclosure toggle inside the transcript.
    if (el.closest(".cv-worked")) return true;
    if (el.closest(".cv-tool.is-toggle, .cv-thought.is-toggle, [data-tool-run]")) return true;
    if (el.closest(".acpmux-edited-head, .acpmux-edited-toggle")) return true;
    if (el.closest(".cv-edit-diff__header, .cv-edit-diff__toggle")) return true;
    if (el.closest(".cv-disclosure__head, .cv-disclosure__toggle")) return true;
    if (
      el.closest(
        ".cv-disclosure button[aria-expanded], .cv-tool button[aria-expanded], .cv-thought button[aria-expanded]",
      )
    )
      return true;
    if (el.closest(".acpmux-edited-section button[aria-expanded], .acpmux-edited-stack button[aria-expanded]"))
      return true;
    if (el.closest(".acpmux-scroll button[aria-expanded]") && !el.closest(".acpmux-composer")) return true;
    return false;
  };

  const blockUnsafe = (event: Event) => {
    // Allow scripted onboarding interactions (e.g., picking Computer Use from the real @ mention menu).
    if (!event.isTrusted) return;
    if (document.documentElement.dataset.onboardingDemo !== "true") return;
    const target = event.target instanceof Element ? event.target : null;
    if (!target) return;
    if (isAllowedInspectionTarget(target)) return;
    // Let scrollbar drags & passive transcript background clicks pass without blocking scroll,
    // while intercepting all interactive controls (Copy, Timeline, Sound, More ..., links, composer).
    if (
      target.closest(
        "button, a, [role='button'], [role='menuitem'], input, textarea, [contenteditable], .acpmux-composer",
      )
    ) {
      event.preventDefault();
      event.stopPropagation();
    }
  };

  document.addEventListener("click", blockUnsafe, true);
  document.addEventListener("pointerdown", blockUnsafe, true);
  document.addEventListener("mousedown", blockUnsafe, true);
}

function getComposerFieldHandle(): ComposerFieldHandle | undefined {
  if (typeof document === "undefined") return undefined;
  const field = document.querySelector<HTMLElement & { acpmuxMarkdownField?: ComposerFieldHandle }>(
    ".acpmux-composer-box .acpmux-md-field, .acpmux-md-field",
  );
  return field?.acpmuxMarkdownField;
}

function clearComposerTypingState() {
  if (typeof document === "undefined") return;
  delete document.documentElement.dataset.onboardingCuTyping;
  delete document.documentElement.dataset.onboardingLosingComposer;
  delete document.documentElement.dataset.onboardingSplashScale;
  document.getElementById("cmux-onb-cu-typer")?.remove();
  const handle = getComposerFieldHandle();
  handle?.reset("");
}

function scrollToBottom() {
  const scroller = document.querySelector<HTMLElement>(".acpmux-scroll");
  if (scroller) scroller.scrollTop = scroller.scrollHeight;
}

type ToolSpec = {
  id: string;
  title: string;
  description: string;
  kind: "read" | "edit" | "execute";
  status: "in_progress" | "completed";
  startedAt: number;
  endedAt?: number;
  path?: string;
  oldText?: string;
  newText?: string;
  command?: string;
  output?: string;
  exitCode?: number;
};

function toolActivity(spec: ToolSpec): AcpmuxActivity {
  return {
    kind: "tool",
    text: spec.title,
    tool: {
      id: spec.id,
      title: spec.title,
      description: spec.description,
      kind: spec.kind,
      status: spec.status,
      startedAt: spec.startedAt,
      ...(spec.endedAt !== undefined ? { endedAt: spec.endedAt } : {}),
      ...(spec.path && spec.oldText !== undefined && spec.newText !== undefined
        ? { diffs: [{ path: spec.path, oldText: spec.oldText, newText: spec.newText, line: 1 }] }
        : {}),
      ...(spec.command ? { command: spec.command, rawInput: { command: spec.command } } : {}),
      ...(spec.output !== undefined ? { output: spec.output } : {}),
      ...(spec.exitCode !== undefined ? { exitCode: spec.exitCode } : {}),
    },
  } as AcpmuxActivity;
}

export function startOnboardingReplay(
  replaceRows: (rows: AcpmuxRow[], fields?: SeedSnapshotFields) => void,
  scenario: OnboardingReplayScenario = "webapp",
  placeTranscript?: (rowId: string | null) => boolean,
): { started: true; scenario: OnboardingReplayScenario } {
  onboardingPrompt.clear();
  installOnboardingInteractionGuard();
  const group = scenario === "api" ? "api" : "webapp";
  activeCancels.get(group)?.();
  const timers: ReturnType<typeof setTimeout>[] = [];
  let rafId = 0;
  let cancelled = false;
  const win = typeof window !== "undefined" ? (window as OnbWindow) : undefined;
  if (group === "webapp" && win) {
    win.__cmuxOnbBeat1Done = false;
  }
  activeCancels.set(group, () => {
    cancelled = true;
    if (rafId) {
      cancelAnimationFrame(rafId);
      rafId = 0;
    }
    clearComposerTypingState();
    for (const t of timers) clearTimeout(t);
    timers.length = 0;
  });

  const followBottom = () => {
    if (cancelled) return;
    if (placeTranscript?.(null)) return;
    scrollToBottom();
  };

  const schedule = (ms: number, fn: () => void) => {
    const id = setTimeout(() => {
      if (cancelled) return;
      fn();
    }, ms);
    timers.push(id);
  };

  const at = Date.now();
  let version = 1;
  const nextVersion = () => {
    version += 1;
    return version;
  };
  const emit = (rows: AcpmuxRow[], isWorking: boolean, extra?: Pick<SeedSnapshotFields, "sinceKey" | "sinceLands">) => {
    replaceRows(rows, { isWorking, summary: {}, ...extra });
  };

  if (scenario === "api") {
    const earlierUserRow: AcpmuxRow = {
      id: "onb-api-prev-user",
      version: 1,
      at: at - 140_000,
      kind: "user",
      text: "Audit the checkout-api webhook and tax handlers before release.",
    };
    const earlierReplyRow: AcpmuxRow = {
      id: "onb-api-prev-msg",
      version: 1,
      at: at - 120_000,
      kind: "assistant",
      text: "Reviewed the Stripe webhook signature check and idempotency store — both pass. One issue found: tax calculation in `src/cart/totals.ts` truncates half-cents instead of rounding half-up.",
      streaming: false,
      textComplete: true,
    };
    const earlierSummaryRow: AcpmuxRow = {
      id: "onb-api-prev-summary",
      version: 1,
      at: at - 118_000,
      kind: "turnSummary",
      status: "completed",
      durationMs: 4200,
    } as AcpmuxRow;
    const userRow: AcpmuxRow = {
      id: "onb-api-user",
      version: 1,
      at: at - 3200,
      kind: "user",
      text: "Fix the tax rounding bug in checkout-api and add regression tests.",
    };
    const apiSinceKey = "onb-api-since";
    const apiSinceRow: AcpmuxRow = {
      id: SINCE_DIVIDER,
      version: 1,
      at: at - 2200,
      kind: SINCE_DIVIDER,
      since: { key: apiSinceKey, seq: 1, turns: 1 },
    };
    const apiAnswer =
      "Fixed half-up tax rounding in `src/cart/totals.ts` using `Math.round` and verified **14/14 tests passing** via `cargo test --workspace`.\n\nThe local server is running on `127.0.0.1:8080` and ready to inspect below.";

    // Already completed before the user clicks the notification: includes cmux's native "1 new message"
    // SinceDivider ribbon directly above "Worked for 1s >" and lands the scroll right on it.
    emit(
      [
        earlierUserRow,
        earlierReplyRow,
        earlierSummaryRow,
        userRow,
        apiSinceRow,
        {
          id: "onb-api-msg",
          version,
          at: at - 1400,
          kind: "assistant",
          text: apiAnswer,
          streaming: false,
          textComplete: true,
        },
        {
          id: "onb-api-summary",
          version,
          at: at - 1200,
          kind: "turnSummary",
          status: "completed",
          durationMs: 1800,
        } as AcpmuxRow,
      ],
      false,
      { sinceKey: apiSinceKey, sinceLands: true },
    );
    let userScrolled = false;
    let stopScrollerResize: (() => void) | null = null;
    let stopFocusVisibility: (() => void) | null = null;
    let focusFrame = 0;
    let pendingFocus = false;
    let scrollLockExpired = false;
    let detachUserListeners: (() => void) | null = null;

    const clearScrollLock = () => {
      stopScrollerResize?.();
      stopScrollerResize = null;
      stopFocusVisibility?.();
      stopFocusVisibility = null;
      if (focusFrame) {
        cancelAnimationFrame(focusFrame);
        focusFrame = 0;
      }
      pendingFocus = false;
      detachUserListeners?.();
      detachUserListeners = null;
    };

    const detachScrollLock = () => {
      stopScrollerResize?.();
      stopScrollerResize = null;
      if (focusFrame) {
        cancelAnimationFrame(focusFrame);
        focusFrame = 0;
      }
      if (pendingFocus && !cancelled && !userScrolled) {
        scrollLockExpired = true;
        return;
      }
      clearScrollLock();
    };

    const prevCancel = activeCancels.get(group);
    activeCancels.set(group, () => {
      clearScrollLock();
      prevCancel?.();
    });

    const focusNewMessage = (force = false): boolean => {
      if (cancelled || (!force && userScrolled)) return false;
      noteUnreadMounted(apiSinceKey);
      noteUnreadNews(apiSinceKey, true);
      noteUnreadCount(apiSinceKey, 1);
      // Keep the native "1 new message" ribbon visible ("above" doesn't start the 5s dissipate timer).
      noteUnreadSide(apiSinceKey, "above", false);
      const scroller = document.querySelector(".acpmux-scroll");
      // Note: `.cv-since` is intentionally a zero-height overlay row (`height: 0px`), so measure
      // `.cv-since__line` or `.cv-since` top without requiring `tRect.height > 0`!
      const sinceHost = document.querySelector(".cv-since") ?? document.getElementById(`acpmux-row-${SINCE_DIVIDER}`);
      const target =
        sinceHost?.querySelector(".cv-since__line") ??
        sinceHost ??
        document.querySelector(".cv-worked") ??
        document.getElementById("acpmux-row-onb-api-msg");
      if (scroller instanceof HTMLElement && target instanceof HTMLElement) {
        const sRect = scroller.getBoundingClientRect();
        const tRect = target.getBoundingClientRect();
        if (sRect.height > 20 && (tRect.top !== 0 || tRect.bottom !== 0)) {
          // Place the "1 new message" divider cleanly near the top of the viewport (with ~28px
          // breathing room so the ribbon and the full finished reply below it stay clearly visible).
          scroller.scrollTop = Math.max(0, scroller.scrollTop + (tRect.top - sRect.top) - 28);
          if (!stopScrollerResize && !scrollLockExpired && !userScrolled) {
            const onUserInput = () => {
              userScrolled = true;
              clearScrollLock();
            };
            scroller.addEventListener("wheel", onUserInput, { passive: true });
            scroller.addEventListener("pointerdown", onUserInput, { passive: true });
            detachUserListeners = () => {
              scroller.removeEventListener("wheel", onUserInput);
              scroller.removeEventListener("pointerdown", onUserInput);
            };
            const doc = scroller.ownerDocument;
            stopScrollerResize = observeElementResize(scroller, () => {
              if (cancelled || userScrolled) return;
              if (isPageHidden(doc)) {
                pendingFocus = true;
                return;
              }
              if (!focusFrame) {
                focusFrame = requestAnimationFrame(() => {
                  focusFrame = 0;
                  if (!cancelled && !userScrolled && !isPageHidden(doc)) focusNewMessage(false);
                });
              }
            });
            stopFocusVisibility = onPageVisibilityChange((hidden) => {
              if (cancelled || userScrolled) return;
              if (hidden) {
                if (focusFrame) {
                  cancelAnimationFrame(focusFrame);
                  focusFrame = 0;
                  pendingFocus = true;
                }
                return;
              }
              if (!pendingFocus) return;
              pendingFocus = false;
              if (scrollLockExpired) {
                clearScrollLock();
              }
              focusNewMessage(false);
            }, doc);
            timers.push(setTimeout(detachScrollLock, 2500));
          }
          return true;
        }
      }
      return false;
    };
    if (win) {
      win.__cmuxOnbFocusNewMessage = () => {
        userScrolled = false;
        scrollLockExpired = false;
        const ok = focusNewMessage(true);
        timers.push(setTimeout(() => focusNewMessage(false), 90));
        timers.push(setTimeout(() => focusNewMessage(false), 260));
        timers.push(setTimeout(() => focusNewMessage(false), 520));
        return ok;
      };
    }
    const scheduleScroll = (ms: number) => {
      const id = setTimeout(() => {
        if (!cancelled) focusNewMessage(false);
      }, ms);
      timers.push(id);
    };
    requestAnimationFrame(() => {
      focusNewMessage(true);
    });
    scheduleScroll(80);
    scheduleScroll(260);
    scheduleScroll(540);
    return { started: true, scenario };
  }

  // Default: "webapp" sped-up real turn with live thinking -> individual tool calls -> streamed reply
  const userRow: AcpmuxRow = {
    id: "onb-web-user",
    version: 1,
    at,
    kind: "user",
    text: onboardingPromptText,
  };

  const thought1: AcpmuxActivity = {
    kind: "thought",
    text: "Inspecting theme tokens in src/styles/theme.css and checking how Header.tsx reads the active color scheme.",
  } as AcpmuxActivity;

  const thought2: AcpmuxActivity = {
    kind: "thought",
    text: [
      "Inspecting `src/styles/theme.css` and `src/components/Header.tsx` to see how surface and text tokens propagate across the dashboard.",
      "",
      "Plan:",
      "1. Add `@media (prefers-color-scheme: dark)` overrides for `--surface` (`#0d0f14`), `--text-primary` (`#f4f6fa`, 16.4:1 contrast), and `--border-subtle` (`#242834`).", // colour-allow: approved immersive onboarding studio palette
      "2. Pass `theme` into `Header.tsx`, attach `data-theme={theme}` on the root header, and render `<ThemeIndicator mode={theme} />`.",
      "3. Run `bun test` to verify token bindings and WCAG AA contrast assertions.",
    ].join("\n"),
  } as AcpmuxActivity;

  const thought3: AcpmuxActivity = {
    kind: "thought",
    text: "Both `theme.css` and `Header.tsx` are updated cleanly. Running `bun test` to verify component rendering and dark-mode contrast ratios before summarizing.",
  } as AcpmuxActivity;

  const readRunning = toolActivity({
    id: "onb-read",
    title: "Read src/styles/theme.css",
    description: "Inspect existing CSS custom properties",
    kind: "read",
    status: "in_progress",
    startedAt: at + 520,
  });
  const readDone = toolActivity({
    id: "onb-read",
    title: "Read src/styles/theme.css",
    description: "Inspect existing CSS custom properties",
    kind: "read",
    status: "completed",
    startedAt: at + 520,
    endedAt: at + 1020,
    output: THEME_BEFORE,
  });

  const editThemeRunning = toolActivity({
    id: "onb-edit-theme",
    title: "Edit src/styles/theme.css",
    description: "Add dark mode color tokens",
    kind: "edit",
    status: "in_progress",
    startedAt: at + 1060,
  });
  const editThemeDone = toolActivity({
    id: "onb-edit-theme",
    title: "Edit src/styles/theme.css",
    description: "Add dark mode color tokens",
    kind: "edit",
    status: "completed",
    startedAt: at + 1060,
    endedAt: at + 1620,
    path: "/Users/dev/webapp/src/styles/theme.css",
    oldText: THEME_BEFORE,
    newText: THEME_AFTER,
  });

  const editHeaderRunning = toolActivity({
    id: "onb-edit-header",
    title: "Edit src/components/Header.tsx",
    description: "Wire theme prop and indicator in Header",
    kind: "edit",
    status: "in_progress",
    startedAt: at + 1660,
  });
  const editHeaderDone = toolActivity({
    id: "onb-edit-header",
    title: "Edit src/components/Header.tsx",
    description: "Wire theme prop and indicator in Header",
    kind: "edit",
    status: "completed",
    startedAt: at + 1660,
    endedAt: at + 2240,
    path: "/Users/dev/webapp/src/components/Header.tsx",
    oldText: HEADER_BEFORE,
    newText: HEADER_AFTER,
  });

  const testRunning = toolActivity({
    id: "onb-test",
    title: "bun test",
    description: "Run component and contrast tests",
    kind: "execute",
    status: "in_progress",
    startedAt: at + 2280,
    command: "bun test",
  });
  const testDone = toolActivity({
    id: "onb-test",
    title: "bun test",
    description: "Run component and contrast tests",
    kind: "execute",
    status: "completed",
    startedAt: at + 2280,
    endedAt: at + 3000,
    command: "bun test",
    exitCode: 0,
    output: [
      "✓ src/styles/theme.tokens.test.ts (6 tests) 28ms",
      "✓ src/components/Header.test.tsx (7 tests) 64ms",
      "✓ src/styles/contrast.wcag.test.ts (5 tests) 50ms",
      "",
      " 18 pass",
      " 0 fail",
      "Ran 18 tests across 3 files. [142ms]",
    ].join("\n"),
  });

  const completedActivity: AcpmuxRow = {
    id: "onb-web-act",
    version: 100,
    at: at + 280,
    kind: "activity",
    toolCount: 4,
    streaming: false,
    items: [thought2, readDone, editThemeDone, editHeaderDone, thought3, testDone],
  };

  // Spotless blank canvas while Get Started expands from the smaller Splash window -> Beat 1
  if (scenario === "webapp-blank") {
    clearComposerTypingState();
    if (typeof document !== "undefined") {
      delete document.documentElement.dataset.onboardingPrestage;
      delete document.documentElement.dataset.onboardingSplashScale;
      document.documentElement.dataset.onboardingLosingComposer = "true";
    }
    emit([], false);
    return { started: true, scenario };
  }

  // Deterministic real-webview scrub target for the Splash -> Get Started -> Beat 1 scrubber:
  // mounts real Acpmux rows directly on demand (`window.__cmuxOnbScrubBeat1(ms)`) with zero fake UI.
  if (scenario === "webapp-scrub") {
    clearComposerTypingState();
    if (typeof document !== "undefined") {
      delete document.documentElement.dataset.onboardingPrestage;
      delete document.documentElement.dataset.onboardingSplashScale;
      document.documentElement.dataset.onboardingLosingComposer = "true";
    }
    let lastBucket = -99;
    const applyScrubMs = (ms: number): boolean => {
      if (cancelled) return false;
      const bucket = ms < 0 ? 0 : ms < 520 ? 1 : ms < 1020 ? 2 : ms < 1540 ? 3 : 4;
      if (bucket === lastBucket) return true;
      lastBucket = bucket;
      if (typeof document !== "undefined") {
        delete document.documentElement.dataset.onboardingPrestage;
        delete document.documentElement.dataset.onboardingSplashScale;
        if (bucket === 0) {
          document.documentElement.dataset.onboardingLosingComposer = "true";
        } else {
          delete document.documentElement.dataset.onboardingLosingComposer;
        }
      }
      if (bucket === 0) {
        emit([], false);
      } else if (bucket === 1) {
        emit([userRow], false);
      } else if (bucket === 2) {
        emit(
          [
            userRow,
            { id: "onb-web-act", version: nextVersion(), at, kind: "activity", streaming: true, items: [thought1] },
          ],
          true,
        );
      } else if (bucket === 3) {
        emit(
          [
            userRow,
            {
              id: "onb-web-act",
              version: nextVersion(),
              at,
              kind: "activity",
              toolCount: 1,
              streaming: true,
              items: [thought2, readRunning],
            },
          ],
          true,
        );
      } else {
        emit(
          [
            userRow,
            {
              id: "onb-web-act",
              version: nextVersion(),
              at,
              kind: "activity",
              toolCount: 2,
              streaming: true,
              items: [thought2, readDone, editThemeRunning],
            },
          ],
          true,
        );
      }
      requestAnimationFrame(followBottom);
      return true;
    };
    if (win) {
      win.__cmuxOnbScrubBeat1 = applyScrubMs;
    }
    applyScrubMs(-1);
    return { started: true, scenario };
  }

  // Instant pre-staged canvas behind Splash: `onboardingPinned` stays true (zero auth/empty flash)
  // while the user prompt remains hidden until Beat 1 lands so it animates in like a live send.
  if (scenario === "webapp-ready") {
    if (typeof document !== "undefined") {
      document.documentElement.dataset.onboardingPrestage = "true";
    }
    emit([userRow], false);
    requestAnimationFrame(followBottom);
    return { started: true, scenario };
  }

  const settledWebappTurn: AcpmuxRow[] = [
    userRow,
    completedActivity,
    {
      id: "onb-web-summary",
      version: 100,
      at: at - 2400,
      kind: "assistant",
      text: WEBAPP_SUMMARY,
      streaming: false,
      textComplete: true,
    },
    {
      id: "onb-web-end",
      version: 100,
      at: at - 1800,
      kind: "turnSummary",
      status: "completed",
      durationMs: 3000,
      toolCount: 4,
    } as AcpmuxRow,
  ];

  // Instant settled multi-turn conversation (zero spinner, zero wait), sized cleanly for the
  // smaller Splash 3-pane `webapp` final-form showcase so both full turns stay in frame with zero overlap.
  if (scenario === "webapp-splash") {
    clearComposerTypingState();
    if (typeof document !== "undefined") {
      delete document.documentElement.dataset.onboardingPrestage;
      document.documentElement.dataset.onboardingSplashScale = "true";
    }
    const splashTurn1User: AcpmuxRow = {
      id: "onb-splash-user-1",
      version: 1,
      at: at - 4800,
      kind: "user",
      text: "Add dark mode to the dashboard.",
    };
    const splashTurn1Reply: AcpmuxRow = {
      id: "onb-splash-reply-1",
      version: 1,
      at: at - 3600,
      kind: "assistant",
      text: "Updated `theme.css`. All 18 tests pass.",
      streaming: false,
      textComplete: true,
    };
    const splashFollowUpUser: AcpmuxRow = {
      id: "onb-splash-cu-user",
      version: 1,
      at: at - 1200,
      kind: "user",
      text: "@browser-use Check the charts.",
    };
    const splashFollowUpReply: AcpmuxRow = {
      id: "onb-splash-cu-summary",
      version: 1,
      at: at - 500,
      kind: "assistant",
      text: "The chart labels are clear in both themes.",
      streaming: false,
      textComplete: true,
    };
    emit([splashTurn1User, splashTurn1Reply, splashFollowUpUser, splashFollowUpReply], false);
    const scrollToTop = () => {
      if (cancelled) return;
      if (placeTranscript?.("onb-splash-user-1")) return;
      const scroller = document.querySelector<HTMLElement>(".acpmux-scroll");
      if (scroller) scroller.scrollTop = 0;
    };
    requestAnimationFrame(scrollToTop);
    schedule(120, scrollToTop);
    return { started: true, scenario };
  }

  const cuQueryText = "verify dark mode and tokens on localhost:5173";
  const cuPromptText = `@browser-use ${cuQueryText}`;
  const cuUserRow: AcpmuxRow = {
    id: "onb-cu-user",
    version: 1,
    at,
    kind: "user",
    text: cuPromptText,
  };
  const cuThought: AcpmuxActivity = {
    kind: "thought",
    text: "Opening `localhost:5173` in the built-in browser to toggle Dark mode, inspect color tokens, scroll down to interactive checks, and approve the build.",
  } as AcpmuxActivity;
  const cuToolRunning = toolActivity({
    id: "onb-cu-browser",
    title: "Browser Use · localhost:5173",
    description: "Verify dark mode toggle, tokens, contrast, and interactive states",
    kind: "execute",
    status: "in_progress",
    startedAt: at + 1700,
  });
  const cuToolDone = toolActivity({
    id: "onb-cu-browser",
    title: "Browser Use · localhost:5173",
    description: "Verified dark mode toggle, tokens, contrast, and interactive states",
    kind: "execute",
    status: "completed",
    startedAt: at + 1700,
    endedAt: at + 7200,
    output: "Dark theme toggled · 4 tokens checked · 16.4:1 AAA contrast · Build approved",
    exitCode: 0,
  });

  const cuReply =
    "Verified dark mode on `localhost:5173` with Browser Use: switched Light to Dark, checked token contrast (**16.4:1 AAA**), confirmed interactive checks, and approved the build.";
  const cuDoneAct: AcpmuxRow = {
    id: "onb-cu-act",
    version: 200,
    at: at - 5500,
    kind: "activity",
    toolCount: 1,
    streaming: false,
    items: [cuThought, cuToolDone],
  };
  const settledBrowserTurn: AcpmuxRow[] = [
    ...settledWebappTurn,
    cuUserRow,
    cuDoneAct,
    {
      id: "onb-cu-summary",
      version: 200,
      at: at - 1200,
      kind: "assistant",
      text: cuReply,
      streaming: false,
      textComplete: true,
    },
    {
      id: "onb-cu-end",
      version: 200,
      at: at - 1160,
      kind: "turnSummary",
      status: "completed",
      durationMs: 6200,
      toolCount: 1,
    } as AcpmuxRow,
  ];

  // Beat 3 Part 1: Prepare the real composer (`acpmuxMarkdownField`) so Swift drives character-by-character
  // typing (`@brow`), opens cmux's real `@` mention popup menu, selects `Browser Use`, types the query,
  // and sends it cleanly into chat with 1:1 synced keystroke SFX.
  if (scenario === "webapp-cu-prepare" || scenario === "webapp-cu-typing") {
    clearComposerTypingState();
    if (typeof document !== "undefined") {
      delete document.documentElement.dataset.onboardingPrestage;
      document.documentElement.dataset.onboardingCuTyping = "true";
    }
    emit(settledWebappTurn, false);
    requestAnimationFrame(() => {
      followBottom();
      const handle = getComposerFieldHandle();
      handle?.reset("");
      handle?.focus(); // focus-route: scripted onboarding composer handle routes focus into the replay field
    });

    if (win) {
      win.__cmuxOnbComposerType = (ch: string) => {
        if (cancelled) return false;
        const handle = getComposerFieldHandle();
        if (!handle) return false;
        handle.focus(); // focus-route: scripted onboarding composer handle routes focus into the replay field
        handle.insertTyped(ch);
        return true;
      };
      win.__cmuxOnbComposerPickMention = () => {
        if (cancelled) return false;
        const menu = document.getElementById("acpmux-mention-menu");
        const rows = menu ? Array.from(menu.querySelectorAll<HTMLElement>('.acpmux-mention-row[role="option"]')) : [];
        const target =
          rows.find((row) => row.dataset.mentionKind === "tool" && /browser use/i.test(row.textContent ?? "")) ??
          rows.find((row) => row.dataset.mentionKind === "tool") ??
          rows[0];
        if (target) {
          target.dispatchEvent(new MouseEvent("mousedown", { button: 0, bubbles: true, cancelable: true }));
          return true;
        }
        const handle = getComposerFieldHandle();
        if (handle) {
          handle.reset("@browser-use ");
          handle.focus(); // focus-route: scripted onboarding composer handle routes focus into the replay field
          return true;
        }
        return false;
      };
      win.__cmuxOnbComposerSend = () => {
        if (cancelled) return false;
        clearComposerTypingState();
        emit([...settledWebappTurn, cuUserRow], false);
        requestAnimationFrame(followBottom);
        schedule(240, () => {
          emit(
            [
              ...settledWebappTurn,
              cuUserRow,
              {
                id: "onb-cu-act",
                version: nextVersion(),
                at: Date.now(),
                kind: "activity",
                toolCount: 1,
                streaming: true,
                items: [cuThought, cuToolRunning],
              },
            ],
            true,
          );
        });
        return true;
      };
      win.__cmuxOnbComposerClear = () => {
        clearComposerTypingState();
        return true;
      };
    }
    return { started: true, scenario };
  }

  // Beat 3 Part 2: Browser Use finished approving the build -> settle chat with a concise reply.
  if (scenario === "webapp-cu-done") {
    clearComposerTypingState();
    if (typeof document !== "undefined") {
      delete document.documentElement.dataset.onboardingPrestage;
    }
    emit(settledBrowserTurn, false);
    requestAnimationFrame(followBottom);
    return { started: true, scenario };
  }

  // Beat 4: Real Computer Use (`@computer-use`) driving macOS Tahoe Calculator (`1,283 × 213 = 273,279`)
  const calcUserRow: AcpmuxRow = {
    id: "onb-calc-user",
    version: 1,
    at,
    kind: "user",
    text: "@computer-use calculate 1283 × 213 in Calculator",
  };
  const calcThought: AcpmuxActivity = {
    kind: "thought",
    text: "Opening macOS Calculator and clicking `1,283 × 213 =` via Computer Use.",
  } as AcpmuxActivity;
  const calcToolRunning = toolActivity({
    id: "onb-calc-tool",
    title: "Computer Use · Calculator",
    description: "Click 1,283 × 213 = in macOS Calculator",
    kind: "execute",
    status: "in_progress",
    startedAt: at + 400,
  });
  const calcToolDone = toolActivity({
    id: "onb-calc-tool",
    title: "Computer Use · Calculator",
    description: "Clicked 1,283 × 213 = in macOS Calculator",
    kind: "execute",
    status: "completed",
    startedAt: at + 400,
    endedAt: at + 4200,
    output: "1,283 × 213 = 273,279",
    exitCode: 0,
  });

  if (scenario === "webapp-calc-prepare") {
    clearComposerTypingState();
    if (typeof document !== "undefined") {
      delete document.documentElement.dataset.onboardingPrestage;
      document.documentElement.dataset.onboardingCuTyping = "true";
    }
    emit(settledBrowserTurn, false);
    requestAnimationFrame(() => {
      followBottom();
      const handle = getComposerFieldHandle();
      handle?.reset("");
      handle?.focus(); // focus-route: scripted onboarding composer handle routes focus into the replay field
    });

    if (win) {
      win.__cmuxOnbComposerType = (ch: string) => {
        if (cancelled) return false;
        const handle = getComposerFieldHandle();
        if (!handle) return false;
        handle.focus(); // focus-route: scripted onboarding composer handle routes focus into the replay field
        handle.insertTyped(ch);
        return true;
      };
      win.__cmuxOnbComposerPickMention = () => {
        if (cancelled) return false;
        const menu = document.getElementById("acpmux-mention-menu");
        const rows = menu ? Array.from(menu.querySelectorAll<HTMLElement>('.acpmux-mention-row[role="option"]')) : [];
        const target =
          rows.find((row) => row.dataset.mentionKind === "tool" && /computer use/i.test(row.textContent ?? "")) ??
          rows.find((row) => row.dataset.mentionKind === "tool") ??
          rows[0];
        if (target) {
          target.dispatchEvent(new MouseEvent("mousedown", { button: 0, bubbles: true, cancelable: true }));
          return true;
        }
        const handle = getComposerFieldHandle();
        if (handle) {
          handle.reset("@computer-use ");
          handle.focus(); // focus-route: scripted onboarding composer handle routes focus into the replay field
          return true;
        }
        return false;
      };
      win.__cmuxOnbComposerSend = () => {
        if (cancelled) return false;
        clearComposerTypingState();
        emit([...settledBrowserTurn, calcUserRow], false);
        requestAnimationFrame(followBottom);
        schedule(220, () => {
          emit(
            [
              ...settledBrowserTurn,
              calcUserRow,
              {
                id: "onb-calc-act",
                version: nextVersion(),
                at: Date.now(),
                kind: "activity",
                toolCount: 1,
                streaming: true,
                items: [calcThought, calcToolRunning],
              },
            ],
            true,
          );
        });
        return true;
      };
      win.__cmuxOnbComposerClear = () => {
        clearComposerTypingState();
        return true;
      };
    }
    return { started: true, scenario };
  }

  if (scenario === "webapp-calc-done") {
    clearComposerTypingState();
    if (typeof document !== "undefined") {
      delete document.documentElement.dataset.onboardingPrestage;
    }
    emit(
      [
        ...settledBrowserTurn,
        calcUserRow,
        {
          id: "onb-calc-act",
          version: 300,
          at: at - 3800,
          kind: "activity",
          toolCount: 1,
          streaming: false,
          items: [calcThought, calcToolDone],
        },
        {
          id: "onb-calc-summary",
          version: 300,
          at,
          kind: "assistant",
          text: "Calculated `1,283 × 213` in Calculator with Computer Use: result is **273,279**.",
          streaming: false,
          textComplete: true,
        },
        {
          id: "onb-calc-end",
          version: 300,
          at: at + 40,
          kind: "turnSummary",
          status: "completed",
          durationMs: 4000,
          toolCount: 1,
        } as AcpmuxRow,
      ],
      false,
    );
    requestAnimationFrame(followBottom);
    return { started: true, scenario };
  }

  // Step 4 of Splash -> Beat 1 (composer already faded blank -> window expanded -> renamed to `webapp`):
  // Mount `[userRow]` hidden for 1 layout frame so the first message bubble rises smoothly onto the
  // blank screen, then continue with live Thinking -> tool calls -> Worked for 4s -> streamed reply.
  if (typeof document !== "undefined") {
    delete document.documentElement.dataset.onboardingSplashScale;
    document.documentElement.dataset.onboardingPrestage = "true";
  }
  emit([userRow], false);
  requestAnimationFrame(followBottom);

  schedule(40, () => {
    if (typeof document !== "undefined") {
      delete document.documentElement.dataset.onboardingLosingComposer;
      delete document.documentElement.dataset.onboardingPrestage;
    }
    requestAnimationFrame(followBottom);
  });

  // 520ms: Live Thinking shimmer fades in cleanly after the user message bubble lands
  schedule(520, () =>
    emit(
      [
        userRow,
        { id: "onb-web-act", version: nextVersion(), at, kind: "activity", streaming: true, items: [thought1] },
      ],
      true,
    ),
  );

  // 1020ms: Thinking deepens + Read theme.css in progress
  schedule(1020, () =>
    emit(
      [
        userRow,
        {
          id: "onb-web-act",
          version: nextVersion(),
          at,
          kind: "activity",
          toolCount: 1,
          streaming: true,
          items: [thought2, readRunning],
        },
      ],
      true,
    ),
  );

  // 1540ms: Read done -> Edit theme.css in progress
  schedule(1540, () =>
    emit(
      [
        userRow,
        {
          id: "onb-web-act",
          version: nextVersion(),
          at,
          kind: "activity",
          toolCount: 2,
          streaming: true,
          items: [thought2, readDone, editThemeRunning],
        },
      ],
      true,
    ),
  );

  // 2060ms: Edit theme.css done -> Edit Header.tsx in progress
  schedule(2060, () =>
    emit(
      [
        userRow,
        {
          id: "onb-web-act",
          version: nextVersion(),
          at,
          kind: "activity",
          toolCount: 3,
          streaming: true,
          items: [thought2, readDone, editThemeDone, editHeaderRunning],
        },
      ],
      true,
    ),
  );

  // 2580ms: Edit Header.tsx done -> Run bun test in progress
  schedule(2580, () =>
    emit(
      [
        userRow,
        {
          id: "onb-web-act",
          version: nextVersion(),
          at,
          kind: "activity",
          toolCount: 4,
          streaming: true,
          items: [thought2, readDone, editThemeDone, editHeaderDone, thought3, testRunning],
        },
      ],
      true,
    ),
  );

  // 3120ms: All tools complete -> smoothly collapses into "Worked for 4s >" before reply streams
  schedule(3120, () => emit([userRow, completedActivity], true));

  const totalSteps = 18;
  for (let step = 1; step <= totalSteps; step += 1) {
    const delay = 3260 + step * 45;
    const isLast = step === totalSteps;
    const endIdx = isLast ? WEBAPP_SUMMARY.length : Math.floor((WEBAPP_SUMMARY.length * step) / totalSteps);
    const slice = WEBAPP_SUMMARY.slice(0, endIdx);
    schedule(delay, () => {
      const summaryVersion = nextVersion();
      const rows: AcpmuxRow[] = [
        userRow,
        completedActivity,
        {
          id: "onb-web-summary",
          version: summaryVersion,
          at: at + 3260,
          kind: "assistant",
          text: slice,
          streaming: !isLast,
          textComplete: isLast,
        },
      ];
      if (isLast) {
        rows.push({
          id: "onb-web-end",
          version: summaryVersion,
          at: at + delay,
          kind: "turnSummary",
          status: "completed",
          durationMs: 4000,
          toolCount: 4,
        } as AcpmuxRow);
      }
      emit(rows, !isLast);
      if (isLast && win) {
        const startedWatchingAt = performance.now();
        const pollRendered = () => {
          if (cancelled) return;
          const summaryEl = document.getElementById("acpmux-row-onb-web-summary");
          const renderedAll = summaryEl?.textContent?.includes("in the live browser.") ?? false;
          const timedOut = performance.now() - startedWatchingAt > 1800;
          if (renderedAll || timedOut) {
            rafId = 0;
            // Land cleanly after the final sentence settles (~4.2s total) so the user can take it in before Beat 2.
            schedule(160, () => {
              if (!cancelled) {
                win.__cmuxOnbBeat1Done = true;
              }
            });
            return;
          }
          rafId = requestAnimationFrame(pollRendered);
        };
        rafId = requestAnimationFrame(pollRendered);
      }
    });
  }

  return { started: true, scenario };
}
