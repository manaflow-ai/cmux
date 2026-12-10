import { useEffect, useLayoutEffect, useRef, useState, type CSSProperties } from "react";
import { Tooltip, TooltipProvider } from "../../../ui/Tooltip";
import { focusRoute } from "../../../ui/focusRoute";
import { setAppLanguage } from "../../shared/appLanguage";
import type { Strings } from "../../shared/i18n";
import type { PageClient } from "../../shared/pageClient";
import { ImmersiveAgentsList, type ImmersiveAgentsState, type ImmersiveAgentItem } from "./ImmersiveAgents";
import { DENSITY_BODY_POINTS, checkedStep, samplePoints, textSizeChoices } from "../../../ui/textSize";
import { Button } from "../../../ui/Button";
import { CMUX_DARK_ICON_DATA_URI, SplashBezelBounceStage } from "./SplashBezelBounceStage";
import realWorkflowAgentsImg from "./assets/real-workflow-agents.png";
import realWorkflowTerminalImg from "./assets/real-workflow-terminal.png";
import { MOTION_MS } from "../../../motion/scale.generated";
import { BrowserImportView } from "../BrowserImportView";
import {
  IMPORT_KIND_LABELS,
  formatImmersiveCounts,
  isActualWebBrowserRow,
  useDarkTemplateIcons,
  type BrowserImportCounts,
} from "../browserImportModel";
import type { ImportDataKind } from "../ops";
import { countsLine, keychainLine, kindLabel as localizedKindLabel } from "../text";
import { tr, trFormat } from "./immStrings";
import "./immersive.css";
import { releaseFlagOn } from "../../../experiments/releaseFlags";

export interface ImmersiveImporterCounts {
  bookmarks: number;
  history: number;
  openTabs: number;
  extensions: number;
  cookies: number;
  passwords: number;
  searchEngines: number;
}

export interface ImmersiveImporterRow {
  kind: "profile" | "awaiting";
  id?: string;
  browser?: string;
  browserName: string;
  profileName?: string | null;
  icon?: { src: string; template: boolean } | null;
  avatar?: { src: string; template: boolean } | null;
  needsFullDiskAccess?: boolean;
  checked?: boolean;
  state?: {
    kind: "idle" | "waiting" | "importing" | "done" | "failed";
    dataKind?: string | null;
    counts?: ImmersiveImporterCounts;
    reason?: string;
  };
  target?: string | null;
}

export interface ImmersiveImporterPayload {
  phase:
    | "idle"
    | "detecting"
    | "ready"
    | "explainingAccess"
    | "confirmingPasswords"
    | "importing"
    | "finished"
    | "cancelled"
    | "failed";
  failure?: string | null;
  rows: ImmersiveImporterRow[];
  editable: boolean;
  targetChoices: Array<{ id: string; name: string }>;
  targetFixed: boolean;
  kindChoices: string[];
  kinds: string[];
  keepsHistoryInSync: boolean;
  offersPasswordCSV: boolean;
  summary?: {
    counts: ImmersiveImporterCounts;
    passwordsSkipped: number;
    passwordsConflicts: number;
    passwordsNotRead: boolean;
    someFailed: boolean;
  } | null;
  access?: {
    browserName: string;
    folder: string;
    requesting: boolean;
    notGranted: boolean;
  } | null;
  consent?: {
    keychainItems: string[];
    includesFirefox: boolean;
    authorizing: boolean;
    denied: boolean;
  } | null;
}

export interface SplashSidebarMetrics {
  dividerX: number;
  sidebarWidth: number;
  toggleCenterX: number;
  toggleCenterY: number;
  toggleSvgSize: number;
  backCenterX: number;
  backCenterY: number;
  forwardCenterX: number;
  forwardCenterY: number;
  arrowSvgSize: number;
  plusCenterX: number;
  plusCenterY: number;
  plusSvgSize: number;
  searchCenterX: number;
  searchCenterBottomY: number;
  searchSvgSize: number;
  avatarCenterX: number;
  avatarCenterBottomY: number;
  avatarDiameter: number;
  avatarInitial: string;
  chiefRowTopY: number;
  chiefRowHeight: number;
  homeIconCenterX: number;
  homeIconCenterY: number;
  homeIconSvgSize: number;
  chiefTextX: number;
  webappRowTopY: number;
  rowHeight: number;
  rowGap: number;
  rowFillLeftX: number;
  rowFillWidth: number;
  rowCornerRadius: number;
  workspaceTextX: number;
  titleFontSize: number;
  titleFontFamily?: string | null;
  trafficLightSize?: number | null;
  trafficLightLeft?: number | null;
  trafficLightTop?: number | null;
  trafficLightGap?: number | null;
}

export interface ImmersiveClassicImportPayload {
  phase:
    | "idle"
    | "checking"
    | "unavailable"
    | "available"
    | "alreadyImported"
    | "importing"
    | "done"
    | "classicRunning"
    | "failed";
  progress: number;
  workspaces: number;
  settingsOnly: boolean;
  message?: string | null;
}

export interface ImmersivePayload {
  immersive: true;
  surface: "overlay" | "tourTop" | "tourBottom";
  stage: string;
  stageIndex: number;
  isExpandingFromSplash: boolean;
  splashRealWindowReady?: boolean;
  splashAudioReady?: boolean;
  beat: number;
  tourCounter: string;
  tourTitle: string;
  tourSubtitle: string;
  tourStatusHint?: string | null;
  tourInteractiveComplete: boolean;
  tourAutoAdvance: boolean;
  isCurrentBeatGated: boolean;
  nextRequiredShortcutID?: string | null;
  missingRequirementHint?: string | null;
  nudgeToken: number;
  nudgeMessage?: string | null;
  isMuted: boolean;
  showDevBar: boolean;
  safeInsets: { top: number; bottom: number; left: number; right: number };
  showcaseRect: { x: number; y: number; width: number; height: number };
  splashWindowRect?: { x: number; y: number; width: number; height: number };
  splashSidebarWidth?: number;
  splashSidebarMetrics?: SplashSidebarMetrics | null;
  splashTabBarHeight?: number;
  windowSurfaceColor?: string;
  memberName: string;
  detectedAgentCount: number;
  appIcon?: string | null;
  computerUseIcon?: string | null;
  splashReplayNonce?: number;
  agentsLoaded: boolean;
  agents: ImmersiveAgentItem[];
  signInAccounts?: ImmersiveAgentsState["signInAccounts"];
  signInReadiness?: ImmersiveAgentsState["signInReadiness"];
  launchAtLogin: boolean;
  accessibilityGranted: boolean;
  screenRecordingGranted: boolean;
  allPermissionsGranted: boolean;
  importer?: ImmersiveImporterPayload | null;
  importerCanStart?: boolean;
  importerFlowProgress?: number | null;
  classicImport?: ImmersiveClassicImportPayload | null;
  workStyle: "gui" | "terminal";
  chromeStyle?: string;
  chromeStyles?: Array<{ id: string; name: string }>;
  density: string;
  densities: Array<{ id: string; name: string }>;
  textSize?: number | null;
  background?: string | null;
  backgrounds: Array<{ id?: string | null; name: string; preview?: string | null }>;
  cues: Array<{ id: string; label: string }>;
  completedShortcuts?: string[];
  featureFlags?: {
    pricingWall: boolean;
    mobileQR: boolean;
    cloud: boolean;
  };
  activeStages?: Array<{ stageIndex: number; label: string }>;
  mobileQRDataURI?: string | null;
  mobileQRURL?: string;
  isSignedInToCmux?: boolean;
  /** Set while onboarding stepped aside for another app, panel or permission alert (System Settings, a sign-in). */
  handoffWait?: { reason: string; placement: string } | null;
  language?: string;
  languageLabel?: string;
  languages?: Array<{ id: string; name: string }>;
}

const HANDOFF_WAIT_STEPS: Record<
  string,
  { whereKey: string; whereFallback: string; stepKey: string; stepFallback: string }
> = {
  accessibility: {
    whereKey: "onboarding.imm.handoff.where.systemSettings",
    whereFallback: "System Settings",
    stepKey: "onboarding.imm.handoff.step.accessibility",
    stepFallback: "Turn on cmux Computer Use under Accessibility.",
  },
  screenRecording: {
    whereKey: "onboarding.imm.handoff.where.systemSettings",
    whereFallback: "System Settings",
    stepKey: "onboarding.imm.handoff.step.screenRecording",
    stepFallback: "Turn on cmux Computer Use under Screen & System Audio Recording.",
  },
  fullDiskAccess: {
    whereKey: "onboarding.imm.handoff.where.systemSettings",
    whereFallback: "System Settings",
    stepKey: "onboarding.imm.handoff.step.fullDiskAccess",
    stepFallback: "Turn on cmux under Full Disk Access.",
  },
  folderAccess: {
    whereKey: "onboarding.imm.handoff.where.folder",
    whereFallback: "the folder window",
    stepKey: "onboarding.imm.handoff.step.folderAccess",
    stepFallback: "Choose the browser’s folder, then Allow Access.",
  },
  importFiles: {
    whereKey: "onboarding.imm.handoff.where.file",
    whereFallback: "the file window",
    stepKey: "onboarding.imm.handoff.step.importFiles",
    stepFallback: "Choose the files your browser exported.",
  },
  passwordCSV: {
    whereKey: "onboarding.imm.handoff.where.browser",
    whereFallback: "your browser",
    stepKey: "onboarding.imm.handoff.step.passwordCSV",
    stepFallback: "Export your passwords, then choose the file.",
  },
  passwordAuthorization: {
    whereKey: "onboarding.imm.handoff.where.password",
    whereFallback: "the password prompt",
    stepKey: "onboarding.imm.handoff.step.passwordAuth",
    stepFallback: "Confirm with Touch ID or your Mac’s password.",
  },
  agentSignIn: {
    whereKey: "onboarding.imm.handoff.where.signIn",
    whereFallback: "the sign-in window",
    stepKey: "onboarding.imm.handoff.step.agentSignIn",
    stepFallback: "Finish signing in, then come back here.",
  },
  cmuxSignIn: {
    whereKey: "onboarding.imm.handoff.where.browser",
    whereFallback: "your browser",
    stepKey: "onboarding.imm.handoff.step.cmuxSignIn",
    stepFallback: "Sign in to cmux, then come back here.",
  },
  checkout: {
    whereKey: "onboarding.imm.handoff.where.browser",
    whereFallback: "your browser",
    stepKey: "onboarding.imm.handoff.step.checkout",
    stepFallback: "Finish on cmux.com, then come back here.",
  },
  externalLink: {
    whereKey: "onboarding.imm.handoff.where.otherApp",
    whereFallback: "another app",
    stepKey: "onboarding.imm.handoff.step.externalLink",
    stepFallback: "Come back here when you’re done.",
  },
};

/** The card's line while the person is in another app, panel or prompt: what to do, where it opened, the way back. */
function HandoffWaitNote({ state, send, strings }: { state: ImmersivePayload; send: SendFn; strings: Strings }) {
  const wait = state.handoffWait;
  if (!wait) return null;
  const copy = HANDOFF_WAIT_STEPS[wait.reason] ?? HANDOFF_WAIT_STEPS.externalLink;
  const whereName = tr(strings, copy.whereKey, copy.whereFallback);
  const stepText = tr(strings, copy.stepKey, copy.stepFallback);
  const where =
    wait.placement === "otherDisplay"
      ? tr(strings, "onboarding.imm.handoff.otherDisplay", " It opened on your other display.")
      : wait.placement === "followed"
        ? tr(strings, "onboarding.imm.handoff.followed", " This window moved to the display it opened on.")
        : "";
  return (
    <div className="imm-settings-wait" role="status" aria-live="polite" data-placement={wait.placement}>
      <div className="imm-settings-wait-title">
        {trFormat(strings, "onboarding.imm.handoff.waiting", "Waiting for you in %@", whereName)}
      </div>
      <div className="imm-settings-wait-detail">
        {stepText}
        {where}
      </div>
      <Button bare type="button" className="imm-quiet-link" onClick={() => send("handoffReturn")}>
        {tr(strings, "onboarding.imm.button.imDone", "I’m Done")}
      </Button>
    </div>
  );
}

const DEFAULT_ACTIVE_STAGES: ReadonlyArray<{ stageIndex: number; label: string }> = [
  { stageIndex: 0, label: "Splash" },
  { stageIndex: 1, label: "Live Tour" },
  { stageIndex: 2, label: "Agents" },
  { stageIndex: 3, label: "Permissions" },
  { stageIndex: 4, label: "Import" },
  { stageIndex: 5, label: "Make Yours" },
  { stageIndex: 6, label: "Card" },
];

function resolveActiveStages(state: ImmersivePayload): ReadonlyArray<{ stageIndex: number; label: string }> {
  if (state.activeStages && state.activeStages.length > 0) return state.activeStages;
  if (!state.featureFlags) return DEFAULT_ACTIVE_STAGES;
  const stages: Array<{ stageIndex: number; label: string }> = [
    { stageIndex: 0, label: "Splash" },
    { stageIndex: 1, label: "Live Tour" },
    { stageIndex: 2, label: "Agents" },
    { stageIndex: 3, label: "Permissions" },
  ];
  if (state.featureFlags.mobileQR) stages.push({ stageIndex: 7, label: "iPhone" });
  stages.push({ stageIndex: 4, label: "Import" });
  stages.push({ stageIndex: 5, label: "Make Yours" });
  if (state.featureFlags.pricingWall && releaseFlagOn("pricingRelease")) stages.push({ stageIndex: 8, label: "Plans" });
  stages.push({ stageIndex: 6, label: "Card" });
  return stages;
}

const PRACTICE_SHORTCUTS = [
  { id: "splitRight", keys: "⌘ D", labelKey: "onboarding.imm.tour.shortcut.splitRight", fallback: "Split Right" },
  {
    id: "focusLocation",
    keys: "⌘ L",
    labelKey: "onboarding.imm.tour.shortcut.focusLocation",
    fallback: "Focus Search",
  },
  { id: "splitDown", keys: "⇧ ⌘ D", labelKey: "onboarding.imm.tour.shortcut.splitDown", fallback: "Split Down" },
  { id: "newSurface", keys: "⌃ `", labelKey: "onboarding.imm.tour.shortcut.newSurface", fallback: "Open Terminal" },
] as const;

const TOUR_BEAT_COPY: Record<number, { titleKey: string; titleFallback: string; subKey: string; subFallback: string }> =
  {
    1: {
      titleKey: "onboarding.imm.tour.beat1.title",
      titleFallback: "Watch your agent work.",
      subKey: "onboarding.imm.tour.beat1.sub",
      subFallback: "Live thinking, tool calls, inline diffs, and streaming answers inside one focused workspace.",
    },
    2: {
      titleKey: "onboarding.imm.tour.beat2.title",
      titleFallback: "Build your workspace with shortcuts.",
      subKey: "onboarding.imm.tour.beat2.sub",
      subFallback: "Press ⌘D to split right, ⌘L for search, ⇧⌘D to split down, then ⌃` for a terminal.",
    },
    3: {
      titleKey: "onboarding.imm.tour.beat3.title",
      titleFallback: "Browser Use & Computer Use.",
      subKey: "onboarding.imm.tour.beat3.sub",
      subFallback: "Mention @browser-use for the built-in browser and @computer-use to drive any native Mac app.",
    },
    4: {
      titleKey: "onboarding.imm.tour.beat4.title",
      titleFallback: "Get notified when an agent finishes.",
      subKey: "onboarding.imm.tour.beat4.sub",
      subFallback:
        "Background workspaces ping you when a task completes. Click checkout-api or press ⇧⌘U to view its finished reply.",
    },
  };

function localizedTourNudgeHint(state: ImmersivePayload, strings: Strings): string {
  if (state.beat === 2 && state.nextRequiredShortcutID) {
    switch (state.nextRequiredShortcutID) {
      case "splitRight":
        return tr(strings, "onboarding.imm.tour.hint.splitRight", "Press ⌘D to split right");
      case "focusLocation":
        return tr(strings, "onboarding.imm.tour.hint.focusLocation", "Press ⌘L to focus search");
      case "visitWebsite":
        return tr(strings, "onboarding.imm.tour.hint.visitWebsite", "Type any URL in the address bar and press ↵");
      case "splitDown":
        return tr(strings, "onboarding.imm.tour.hint.splitDown", "Press ⇧⌘D to split down");
      case "newSurface":
        return tr(strings, "onboarding.imm.tour.hint.newSurface", "Press ⌃` to open a terminal");
    }
  }
  if (state.beat === 4 && !state.tourInteractiveComplete) {
    return tr(strings, "onboarding.imm.tour.hint.jumpBack", "Click checkout-api or press ⇧⌘U");
  }
  return state.nudgeMessage || tr(strings, "onboarding.imm.tour.hint.completeFirst", "Complete this step first");
}

const IDLE_CTA_SHAKE_MS = 5000;
const IDLE_CTA_SHAKE_DUR_MS = 400;

/**
 * Triggers a friendly recurring CTA shake after 5s of zero interaction (and every 5s thereafter)
 * once the current screen's animation or required step is finished. Resets on any user input or
 * state change and stays silent under `prefers-reduced-motion: reduce`.
 */
function useIdleCtaShake(enabled: boolean, activityKey: string): boolean {
  const [idleShaking, setIdleShaking] = useState(false);

  useEffect(() => {
    if (!enabled) {
      setIdleShaking(false);
      return;
    }
    const reduced = typeof window !== "undefined" && window.matchMedia?.("(prefers-reduced-motion: reduce)").matches;
    if (reduced) {
      setIdleShaking(false);
      return;
    }

    let waitTimer: number | null = null;
    let pulseTimer: number | null = null;
    let rafId = 0;

    const clearTimers = () => {
      if (waitTimer !== null) {
        window.clearTimeout(waitTimer);
        waitTimer = null;
      }
      if (pulseTimer !== null) {
        window.clearTimeout(pulseTimer);
        pulseTimer = null;
      }
      if (rafId) {
        window.cancelAnimationFrame(rafId);
        rafId = 0;
      }
    };

    const scheduleNext = () => {
      if (waitTimer !== null) window.clearTimeout(waitTimer);
      waitTimer = window.setTimeout(() => {
        waitTimer = null;
        setIdleShaking(false);
        rafId = window.requestAnimationFrame(() => {
          rafId = 0;
          setIdleShaking(true);
          if (pulseTimer !== null) window.clearTimeout(pulseTimer);
          pulseTimer = window.setTimeout(() => {
            setIdleShaking(false);
            pulseTimer = null;
            scheduleNext();
          }, IDLE_CTA_SHAKE_DUR_MS);
        });
      }, IDLE_CTA_SHAKE_MS);
    };

    const onActivity = () => {
      clearTimers();
      setIdleShaking(false);
      scheduleNext();
    };

    scheduleNext();
    window.addEventListener("pointerdown", onActivity, true);
    window.addEventListener("keydown", onActivity, true);
    window.addEventListener("wheel", onActivity, { capture: true, passive: true });
    window.addEventListener("input", onActivity, true);
    window.addEventListener("change", onActivity, true);

    return () => {
      clearTimers();
      setIdleShaking(false);
      window.removeEventListener("pointerdown", onActivity, true);
      window.removeEventListener("keydown", onActivity, true);
      window.removeEventListener("wheel", onActivity, true);
      window.removeEventListener("input", onActivity, true);
      window.removeEventListener("change", onActivity, true);
    };
  }, [enabled, activityKey]);

  return idleShaking;
}

export function ImmersiveOnboardingRoot(props: {
  client: PageClient;
  initial: ImmersivePayload;
  /** The onboarding page's strings (main.tsx), for the card's Agents list. */
  strings: Strings;
}) {
  // One tooltip group for the page: the hover delay of the title tooltips it replaced (ui/hoverIntent.ts).
  return (
    <TooltipProvider>
      <ImmersiveOnboardingPage {...props} />
    </TooltipProvider>
  );
}

function ImmersiveOnboardingPage({
  client,
  initial,
  strings,
}: {
  client: PageClient;
  initial: ImmersivePayload;
  strings: Strings;
}) {
  const [state, setState] = useState<ImmersivePayload>(initial);
  const [finaleLaunching, setFinaleLaunching] = useState(false);
  const [scrubHidesTopChrome, setScrubHidesTopChrome] = useState(false);
  const [splashIdle, setSplashIdle] = useState(false);
  const [agentsInlineSignIn, setAgentsInlineSignIn] = useState(false);
  const [ctaHop, setCtaHop] = useState(false);
  const ctaHopTimerRef = useRef<number | null>(null);
  const lastCtaHopAtRef = useRef(0);
  // Pre-decode installed browser icons & dark-template probe while Permissions is on screen so
  // Stage 5 (Import) lands with zero icon pop-in or vertical layout shift.
  useDarkTemplateIcons(state.importer?.rows ?? []);

  useEffect(() => {
    if (state.stageIndex !== 6) setFinaleLaunching(false);
    if (state.stageIndex !== 2) setAgentsInlineSignIn(false);
    if (state.stageIndex !== 0) {
      setScrubHidesTopChrome(false);
      setSplashIdle(false);
    }
  }, [state.stageIndex]);

  const overlayCtaReady =
    state.surface === "overlay" &&
    !finaleLaunching &&
    !state.handoffWait &&
    state.stageIndex === 0 &&
    splashIdle &&
    !state.isExpandingFromSplash &&
    !scrubHidesTopChrome;

  const overlayActivityKey = [state.stageIndex, state.splashReplayNonce, state.handoffWait ?? ""].join("|");

  const overlayIdleShake = useIdleCtaShake(overlayCtaReady, overlayActivityKey);

  useEffect(() => {
    return () => {
      if (ctaHopTimerRef.current !== null) window.clearTimeout(ctaHopTimerRef.current);
    };
  }, []);

  const triggerOverlayCtaHop = () => {
    const now = performance.now();
    if (now - lastCtaHopAtRef.current < 450) return;
    lastCtaHopAtRef.current = now;
    if (ctaHopTimerRef.current !== null) window.clearTimeout(ctaHopTimerRef.current);
    setCtaHop(false);
    window.requestAnimationFrame(() => {
      setCtaHop(true);
      ctaHopTimerRef.current = window.setTimeout(() => {
        setCtaHop(false);
        ctaHopTimerRef.current = null;
      }, 400);
    });
  };

  useEffect(() => {
    document.documentElement.classList.add("cmux-immersive");
    let cancelled = false;
    let unsubscribe: (() => void) | null = null;
    // Subscribe immediately for live updates; `initial` was just fetched by `main.tsx` right
    // before mount, so skip a redundant second `cmux.onboarding.state` IPC round-trip on startup.
    void client
      .subscribe<ImmersivePayload>("cmux.onboarding.changed", (next) => {
        if (!cancelled && next && typeof next === "object" && (next as { immersive?: boolean }).immersive) {
          setState(next);
        }
      })
      .then((unsub) => {
        if (cancelled) unsub();
        else unsubscribe = unsub;
      });
    return () => {
      cancelled = true;
      unsubscribe?.();
      document.documentElement.classList.remove("cmux-immersive");
    };
  }, [client]);

  useEffect(() => {
    if (state.language === undefined) return;
    void setAppLanguage(state.language === "system" ? null : state.language);
  }, [state.language]);

  const send = (action: string, extra: Record<string, unknown> = {}) => {
    void client.call("cmux.onboarding.immersive", { action, ...extra }).catch(() => {});
  };

  const completedShortcuts = new Set(state.completedShortcuts ?? []);

  if (state.surface === "tourTop") {
    return <TourTopHUD state={state} send={send} strings={strings} />;
  }
  if (state.surface === "tourBottom") {
    return (
      <TourBottomHUD
        state={state}
        send={send}
        strings={strings}
        completedShortcuts={completedShortcuts}
        onTriggerShortcut={(id) => {
          send("triggerShortcut", { id });
        }}
      />
    );
  }

  const safeStyle: CSSProperties = {
    paddingTop: state.safeInsets.top,
    paddingBottom: state.safeInsets.bottom,
    paddingLeft: state.safeInsets.left,
    paddingRight: state.safeInsets.right,
  };

  return (
    <div
      className="imm-root"
      style={safeStyle}
      data-cta-hop={ctaHop}
      data-idle-shake={overlayIdleShake && !ctaHop}
      onPointerDown={(e) => {
        if (state.stageIndex === 5 || state.isExpandingFromSplash || finaleLaunching || scrubHidesTopChrome) return;
        const target = e.target as HTMLElement | null;
        if (
          target?.closest(
            "button, input, select, textarea, a, .imm-glass-card, .imm-top-chrome, .imm-bb-scrubber, .imm-bb-scrubber-pill, .imm-step-dots",
          )
        ) {
          return;
        }
        triggerOverlayCtaHop();
      }}
    >
      <div
        className="imm-top-chrome"
        data-fading={state.isExpandingFromSplash || finaleLaunching || scrubHidesTopChrome}
        style={{
          top: state.safeInsets.top,
          left: state.safeInsets.left,
          right: state.safeInsets.right,
        }}
      >
        <LeftChrome state={state} send={send} strings={strings} />
        <RightChrome state={state} send={send} strings={strings} />
      </div>

      {state.stageIndex === 0 && (
        <SplashBezelBounceStage
          state={state}
          send={send}
          strings={strings}
          dots={<StepDots state={state} send={send} />}
          onScrubTopChromeHiddenChange={setScrubHidesTopChrome}
          onSplashIdleChange={setSplashIdle}
        />
      )}
      {state.stageIndex === 2 && (
        <AgentsStage
          state={state}
          send={send}
          client={client}
          strings={strings}
          onInlineSignInChange={(active) => {
            setAgentsInlineSignIn(active);
            send("setInlineSignInActive", { active });
          }}
        />
      )}
      {state.stageIndex === 3 && <PermissionsStage state={state} send={send} strings={strings} />}
      {state.stageIndex === 7 && <MobileQRStage state={state} send={send} strings={strings} />}
      {state.stageIndex === 4 && <ImportStage state={state} send={send} strings={strings} />}
      {state.stageIndex === 5 && <PersonalizeStage state={state} send={send} strings={strings} />}
      {state.stageIndex === 8 && <PricingWallStage state={state} send={send} strings={strings} />}
      {state.stageIndex === 6 && (
        <WelcomeCardStage state={state} send={send} strings={strings} onLaunchingChange={setFinaleLaunching} />
      )}

      <LanguageButton
        state={state}
        send={send}
        strings={strings}
        className="imm-lang-btn-overlay"
        fading={state.isExpandingFromSplash || finaleLaunching || scrubHidesTopChrome}
        style={{
          right: state.safeInsets.right + 24,
          bottom: Math.max(18, state.safeInsets.bottom * 0.42),
        }}
      />
    </div>
  );
}

type SendFn = (action: string, extra?: Record<string, unknown>) => void;

function LeftChrome({ state, send, strings }: { state: ImmersivePayload; send: SendFn; strings: Strings }) {
  const postDemoStages = resolveActiveStages(state).filter((step) => step.stageIndex !== 0 && step.stageIndex !== 1);
  const postDemoIdx = postDemoStages.findIndex((step) => step.stageIndex === state.stageIndex);
  const canGoBack = postDemoIdx > 0;
  const classicImporting = state.classicImport?.phase === "importing";
  const backLabel = tr(strings, "onboarding.button.back", "Back");
  return (
    <div className="imm-left-controls">
      {canGoBack && (
        <Button
          bare
          type="button"
          className="imm-skip-btn imm-back-btn"
          aria-label={backLabel}
          disabled={classicImporting}
          onClick={() => send("goBack")}
        >
          <svg
            width="13"
            height="13"
            viewBox="0 0 16 16"
            fill="none"
            stroke="currentColor"
            strokeWidth="1.75"
            strokeLinecap="round"
            strokeLinejoin="round"
            aria-hidden="true"
          >
            <path d="M10.25 3.5L5.75 8L10.25 12.5" />
          </svg>
          <span>{backLabel}</span>
        </Button>
      )}
      <DevBarSlot state={state} send={send} />
    </div>
  );
}

function RightChrome({ state, send, strings }: { state: ImmersivePayload; send: SendFn; strings: Strings }) {
  return (
    <div className="imm-right-controls">
      <Button
        bare
        type="button"
        className="imm-icon-btn"
        data-muted={state.isMuted}
        aria-label={
          state.isMuted
            ? tr(strings, "onboarding.imm.chrome.unmute", "Unmute sound")
            : tr(strings, "onboarding.imm.chrome.mute", "Mute sound")
        }
        onClick={() => send("toggleMute")}
      >
        {state.isMuted ? (
          <svg
            width="14"
            height="14"
            viewBox="0 0 24 24"
            fill="none"
            stroke="currentColor"
            strokeWidth="2"
            strokeLinecap="round"
            strokeLinejoin="round"
          >
            <path d="M11 5L6 9H2v6h4l5 4V5z" />
            <line x1="22" y1="9" x2="16" y2="15" />
            <line x1="16" y1="9" x2="22" y2="15" />
            <line x1="2" y1="2" x2="22" y2="22" />
          </svg>
        ) : (
          <svg
            width="14"
            height="14"
            viewBox="0 0 24 24"
            fill="none"
            stroke="currentColor"
            strokeWidth="2"
            strokeLinecap="round"
            strokeLinejoin="round"
          >
            <path d="M11 5L6 9H2v6h4l5 4V5z" />
            <path d="M15.54 8.46a5 5 0 0 1 0 7.07" />
            <path d="M19.07 4.93a10 10 0 0 1 0 14.14" />
          </svg>
        )}
      </Button>

      {state.stageIndex !== 6 && (
        <Button
          bare
          type="button"
          className="imm-skip-btn"
          disabled={state.classicImport?.phase === "importing"}
          onClick={() => send("finish", { completed: false })}
        >
          {tr(strings, "onboarding.button.skip", "Skip")}
        </Button>
      )}
    </div>
  );
}

function LanguageButton({
  state,
  send,
  strings,
  className,
  style,
  fading,
}: {
  state: ImmersivePayload;
  send: SendFn;
  strings: Strings;
  className?: string;
  style?: CSSProperties;
  fading?: boolean;
}) {
  const btnRef = useRef<HTMLButtonElement | null>(null);
  const label = state.languageLabel || "English";
  return (
    <Button
      bare
      ref={btnRef}
      type="button"
      className={className ? `imm-lang-btn ${className}` : "imm-lang-btn"}
      style={style}
      data-fading={fading || undefined}
      aria-label={trFormat(strings, "onboarding.imm.chrome.language", "Language: %@", label)}
      aria-haspopup="menu"
      onClick={() => {
        const rect = btnRef.current?.getBoundingClientRect();
        send("openLanguageMenu", {
          rect: rect
            ? { left: rect.left, top: rect.top, width: rect.width, height: rect.height }
            : { left: 0, top: 0, width: 0, height: 0 },
        });
      }}
    >
      <svg
        className="imm-lang-globe"
        width="13"
        height="13"
        viewBox="0 0 24 24"
        fill="none"
        stroke="currentColor"
        strokeWidth="1.75"
        strokeLinecap="round"
        strokeLinejoin="round"
        aria-hidden="true"
      >
        <circle cx="12" cy="12" r="9.5" />
        <path d="M2.8 12h18.4" />
        <path d="M12 2.5a14.2 14.2 0 0 1 3.6 9.5 14.2 14.2 0 0 1-3.6 9.5 14.2 14.2 0 0 1-3.6-9.5A14.2 14.2 0 0 1 12 2.5z" />
      </svg>
      <span className="imm-lang-label">{label}</span>
      <svg
        className="imm-lang-chevron"
        width="10"
        height="10"
        viewBox="0 0 16 16"
        fill="none"
        stroke="currentColor"
        strokeWidth="1.75"
        strokeLinecap="round"
        strokeLinejoin="round"
        aria-hidden="true"
      >
        <path d="M4.5 6.5L8 10L11.5 6.5" />
      </svg>
    </Button>
  );
}

function DevBarSlot({ state, send }: { state: ImmersivePayload; send: SendFn }) {
  if (!state.showDevBar) {
    return (
      <Button bare type="button" className="imm-skip-btn" onClick={() => send("toggleDevBar")}>
        Dev
      </Button>
    );
  }
  const activeStages = resolveActiveStages(state);
  return (
    <div className="imm-dev-bar">
      <span className="imm-dev-label">DEV · HMR</span>
      {activeStages.map((step, idx) =>
        step.stageIndex === 1 ? (
          [1, 2, 3, 4].map((b, i) => (
            <Button
              bare
              key={`beat-${b}`}
              type="button"
              className="imm-dev-chip"
              data-active={state.stageIndex === 1 && state.beat === b}
              onClick={() => send("setBeat", { beat: b })}
            >
              {`${idx + 1}${String.fromCharCode(97 + i)}`}
            </Button>
          ))
        ) : (
          <Button
            bare
            key={step.stageIndex}
            type="button"
            className="imm-dev-chip"
            data-active={state.stageIndex === step.stageIndex}
            onClick={() => send("goTo", { stageIndex: step.stageIndex })}
          >
            {`${idx + 1} ${step.label}`}
          </Button>
        ),
      )}

      <span className="imm-dev-sep" />

      <Button bare type="button" className="imm-dev-action" onClick={() => send("refreshFeatureFlags")}>
        Flags
      </Button>
      <Button bare type="button" className="imm-dev-action" onClick={() => send("replay")}>
        Replay
      </Button>
      <Tooltip /* tooltip-allow: says what Reset clears */ label="Clean up all demo workspaces and reset to Splash">
        <Button bare type="button" className="imm-dev-action" data-tone="warn" onClick={() => send("resetDemo")}>
          Reset
        </Button>
      </Tooltip>
      {state.stageIndex === 3 && (
        <Button bare type="button" className="imm-dev-action" onClick={() => send("simGrant")}>
          Sim Grant
        </Button>
      )}
      {state.stageIndex === 1 && (
        <Button
          bare
          type="button"
          className="imm-dev-chip"
          data-active={state.tourAutoAdvance}
          onClick={() => send("toggleAuto")}
        >
          {state.tourAutoAdvance ? "Auto On" : "Auto Off"}
        </Button>
      )}

      <select
        className="imm-dev-select"
        aria-label="Test sound cue"
        value=""
        onChange={(e) => {
          if (e.target.value) send("playCue", { cue: e.target.value });
        }}
      >
        <option value="">SFX</option>
        {state.cues.map((c) => (
          <option key={c.id} value={c.id}>
            {c.label}
          </option>
        ))}
      </select>

      <Tooltip label="Hide Dev bar (Cmd+Opt+D)">
        <Button
          bare
          type="button"
          className="imm-dev-close"
          aria-label="Hide Dev bar"
          onClick={() => send("toggleDevBar")}
        >
          ×
        </Button>
      </Tooltip>
    </div>
  );
}

function StepDots({ state, send }: { state: ImmersivePayload; send: SendFn }) {
  if (state.stageIndex === 0 || state.stageIndex === 1) return null;
  const classicImporting = state.classicImport?.phase === "importing";
  const stages = resolveActiveStages(state).filter((step) => step.stageIndex !== 0 && step.stageIndex !== 1);
  return (
    <div className="imm-dots" role="navigation" aria-label="Onboarding steps">
      {stages.map((step, idx) => (
        <Button
          bare
          key={step.stageIndex}
          type="button"
          className="imm-dot-btn"
          data-active={state.stageIndex === step.stageIndex}
          aria-label={`Step ${idx + 1}: ${step.label}`}
          aria-current={state.stageIndex === step.stageIndex ? "step" : undefined}
          disabled={classicImporting}
          onClick={() => send("goTo", { stageIndex: step.stageIndex })}
        >
          <span className="imm-dot" />
        </Button>
      ))}
    </div>
  );
}

/* =========================================================================
 * Stage 2: Tour Top & Bottom HUDs (Gated Interactive Steps + Tactile Nudge)
 * ========================================================================= */

function TourTopHUD({ state, send, strings }: { state: ImmersivePayload; send: SendFn; strings: Strings }) {
  const beatSpec = TOUR_BEAT_COPY[state.beat];
  const resolvedTitle = beatSpec
    ? tr(strings, beatSpec.titleKey, state.tourTitle || beatSpec.titleFallback)
    : state.tourTitle;
  const resolvedSubtitle = beatSpec
    ? tr(strings, beatSpec.subKey, state.tourSubtitle || beatSpec.subFallback)
    : state.tourSubtitle;
  const [prevCopy, setPrevCopy] = useState<{
    key: number;
    counter: string;
    title: string;
    subtitle: string;
  } | null>(null);
  const lastBeatRef = useRef({
    beat: state.beat,
    counter: state.tourCounter,
    title: resolvedTitle,
    subtitle: resolvedSubtitle,
  });

  useEffect(() => {
    const prev = lastBeatRef.current;
    if (prev.beat !== state.beat) {
      setPrevCopy({
        key: prev.beat,
        counter: prev.counter,
        title: prev.title,
        subtitle: prev.subtitle,
      });
      lastBeatRef.current = {
        beat: state.beat,
        counter: state.tourCounter,
        title: resolvedTitle,
        subtitle: resolvedSubtitle,
      };
      const t = window.setTimeout(() => setPrevCopy(null), 320);
      return () => window.clearTimeout(t);
    }
    lastBeatRef.current = {
      beat: state.beat,
      counter: state.tourCounter,
      title: resolvedTitle,
      subtitle: resolvedSubtitle,
    };
  }, [state.beat, state.tourCounter, resolvedTitle, resolvedSubtitle]);

  const readyToContinue =
    !state.isCurrentBeatGated &&
    (state.beat === 2 || ((state.beat === 3 || state.beat === 4) && state.tourInteractiveComplete));

  return (
    <div
      className="imm-tour-top"
      onPointerDown={(e) => {
        if (!readyToContinue) return;
        const target = e.target as HTMLElement | null;
        if (target?.closest("button, input, a, .imm-top-chrome, .imm-tl-dock, .imm-tl-pill")) return;
        send("nudgeContinue");
      }}
    >
      <div className="imm-top-chrome">
        <LeftChrome state={state} send={send} strings={strings} />
        <RightChrome state={state} send={send} strings={strings} />
      </div>

      <div className="imm-tour-meta">
        <span className="imm-glass-slot imm-tour-counter-slot">
          {prevCopy && (
            <span key={`out-${prevCopy.key}`} className="imm-tour-counter imm-glass-out" aria-hidden="true">
              {prevCopy.counter}
            </span>
          )}
          <span key={`in-${state.beat}`} className="imm-tour-counter imm-glass-in">
            {state.tourCounter}
          </span>
        </span>
      </div>

      <div className="imm-glass-slot imm-tour-title-slot">
        {prevCopy && (
          <h1 key={`out-${prevCopy.key}`} className="imm-tour-title imm-glass-out" aria-hidden="true">
            {prevCopy.title}
          </h1>
        )}
        <h1 key={`in-${state.beat}`} className="imm-tour-title imm-glass-in">
          {resolvedTitle}
        </h1>
      </div>

      <div className="imm-glass-slot imm-tour-sub-slot">
        {prevCopy && (
          <p key={`out-${prevCopy.key}`} className="imm-tour-sub imm-glass-out" aria-hidden="true">
            {prevCopy.subtitle}
          </p>
        )}
        <p key={`in-${state.beat}`} className="imm-tour-sub imm-glass-in imm-glass-sub">
          {resolvedSubtitle}
        </p>
      </div>
    </div>
  );
}

function TourBottomHUD({
  state,
  send,
  strings,
  completedShortcuts,
  onTriggerShortcut,
}: {
  state: ImmersivePayload;
  send: SendFn;
  strings: Strings;
  completedShortcuts: Set<string>;
  onTriggerShortcut: (id: string) => void;
}) {
  const [shaking, setShaking] = useState(false);
  const lastTokenRef = useRef(state.nudgeToken);
  const shakeTimerRef = useRef<number | null>(null);

  useEffect(() => {
    if (state.nudgeToken > lastTokenRef.current) {
      lastTokenRef.current = state.nudgeToken;
      if (shakeTimerRef.current !== null) window.clearTimeout(shakeTimerRef.current);
      setShaking(false);
      const raf = window.requestAnimationFrame(() => {
        setShaking(true);
        shakeTimerRef.current = window.setTimeout(() => {
          setShaking(false);
          shakeTimerRef.current = null;
        }, 400);
      });
      return () => {
        window.cancelAnimationFrame(raf);
      };
    }
    lastTokenRef.current = state.nudgeToken;
  }, [state.nudgeToken]);

  useEffect(() => {
    return () => {
      if (shakeTimerRef.current !== null) window.clearTimeout(shakeTimerRef.current);
    };
  }, []);

  const isGated = state.isCurrentBeatGated;
  const isFinalBeat = state.beat === 4;
  const showNextStyle = !isGated;
  const isNudged = Boolean(state.nudgeMessage) && isGated;
  const hideControls = state.beat === 1 || (state.beat === 3 && !state.tourInteractiveComplete);
  const readyToContinue = !hideControls && !isGated;
  const tourIdleShaking = useIdleCtaShake(
    readyToContinue,
    `${state.stageIndex}|${state.beat}|${state.tourInteractiveComplete ? 1 : 0}|${state.nudgeToken}`,
  );

  const primaryLabel = isNudged
    ? localizedTourNudgeHint(state, strings)
    : isFinalBeat
      ? tr(strings, "onboarding.imm.button.next", "Next")
      : tr(strings, "onboarding.button.continue", "Continue");

  return (
    <div
      className="imm-tour-bottom"
      onPointerDown={(e) => {
        if (!readyToContinue) return;
        const target = e.target as HTMLElement | null;
        if (target?.closest("button, input, a, .imm-tl-dock, .imm-tl-pill, .imm-step-dots")) return;
        send("nudgeContinue");
      }}
    >
      {!hideControls && (
        <div
          key={`ctrl-${state.beat}-${state.beat === 3 ? state.tourInteractiveComplete : "on"}`}
          className="imm-tour-controls"
          data-beat={state.beat}
        >
          {state.beat === 2 && (
            <div className="imm-shortcut-strip">
              {PRACTICE_SHORTCUTS.map((sc, idx) => {
                const done = completedShortcuts.has(sc.id);
                const isNext = !done && state.nextRequiredShortcutID === sc.id;
                return (
                  <Button
                    bare
                    key={sc.id}
                    type="button"
                    className="imm-keycap-pill"
                    disabled={done}
                    data-done={done}
                    data-next={isNext}
                    data-nudge={isNext && (shaking || isNudged)}
                    onClick={() => {
                      if (!done) onTriggerShortcut(sc.id);
                    }}
                  >
                    <span className="imm-step-num">{done ? "✓" : idx + 1}</span>
                    <span className="imm-kbd" dir="ltr">
                      {sc.keys}
                    </span>
                    <span>{tr(strings, sc.labelKey, sc.fallback)}</span>
                  </Button>
                );
              })}
            </div>
          )}

          <Button
            bare
            type="button"
            className={showNextStyle ? "imm-primary-pill imm-tour-next" : "imm-continue-pill"}
            data-gated={isGated}
            data-nudged={isNudged}
            data-shake={shaking}
            data-idle-shake={tourIdleShaking && !shaking}
            onMouseEnter={() => {
              if (!isGated) send("playCue", { cue: "hover" });
            }}
            onClick={() => send("advance")}
          >
            {isGated && !isNudged && (
              <svg
                width="11"
                height="11"
                viewBox="0 0 24 24"
                fill="none"
                stroke="currentColor"
                strokeWidth="2.3"
                aria-hidden="true"
              >
                <rect x="4" y="11" width="16" height="10" rx="2" />
                <path d="M8 11V7a4 4 0 0 1 8 0v4" />
              </svg>
            )}
            <span>{primaryLabel}</span>
            {!isGated && (
              <span className="imm-enter-cap" aria-hidden="true">
                ↵
              </span>
            )}
          </Button>

          {isGated && (
            <Button bare type="button" className="imm-quiet-skip" onClick={() => send("advance", { force: true })}>
              {tr(strings, "onboarding.imm.button.skipStep", "Skip step")}
            </Button>
          )}
        </div>
      )}

      <StepDots state={state} send={send} />
      <LanguageButton state={state} send={send} strings={strings} className="imm-lang-btn-tour" />
    </div>
  );
}

function AgentsStage({
  state,
  send,
  client,
  strings,
  onInlineSignInChange,
}: {
  state: ImmersivePayload;
  send: SendFn;
  client: PageClient;
  strings: Strings;
  onInlineSignInChange: (active: boolean) => void;
}) {
  return (
    <div className="imm-card-stage">
      <div className="imm-glass-card">
        <div className="imm-card-header">
          <img className="imm-card-icon" src={CMUX_DARK_ICON_DATA_URI} alt="cmux" />
          <h1 className="imm-card-title">{tr(strings, "onboarding.imm.agents.title", "Configure Your Agents")}</h1>
          <p className="imm-card-sub">
            {tr(strings, "onboarding.imm.agents.sub", "cmux automatically detected your coding agents and CLIs.")}
          </p>
        </div>

        <ImmersiveAgentsList
          client={client}
          state={state}
          send={send}
          strings={strings}
          onInlineSignInChange={onInlineSignInChange}
        />

        <div className="imm-row">
          <div>
            <div className="imm-row-title">{tr(strings, "onboarding.imm.agents.launchAtLogin", "Launch at Login")}</div>
            <div className="imm-row-detail">
              {tr(
                strings,
                "onboarding.imm.agents.launchAtLoginDetail",
                "Keep your workspaces ready when macOS starts.",
              )}
            </div>
          </div>
          <Button
            bare
            type="button"
            role="switch"
            // ui/Button's own tabIndex, said so jsx-a11y sees the switch is tabbable through the component.
            tabIndex={0}
            aria-checked={state.launchAtLogin}
            className="imm-switch"
            data-on={state.launchAtLogin}
            onClick={() => send("toggleLaunchAtLogin")}
          >
            <span className="imm-switch-thumb" />
          </Button>
        </div>

        <HandoffWaitNote state={state} send={send} strings={strings} />

        <Button
          bare
          type="button"
          className="imm-primary-full"
          onMouseEnter={() => send("playCue", { cue: "hover" })}
          onClick={() => send("nextStage")}
        >
          <span>{tr(strings, "onboarding.imm.button.next", "Next")}</span>
          <span className="imm-enter-cap" aria-hidden="true">
            ↵
          </span>
        </Button>
      </div>

      <StepDots state={state} send={send} />
    </div>
  );
}

function PermissionsStage({ state, send, strings }: { state: ImmersivePayload; send: SendFn; strings: Strings }) {
  return (
    <div className="imm-card-stage">
      <div className="imm-glass-card imm-perms-card">
        <div className="imm-card-header">
          {(state.computerUseIcon || state.appIcon) && (
            <img className="imm-card-icon imm-perms-icon" src={state.computerUseIcon || state.appIcon || ""} alt="" />
          )}
          <h1 className="imm-card-title">{tr(strings, "onboarding.imm.perms.title", "Enable Computer Use")}</h1>
          <p className="imm-card-sub">
            {tr(
              strings,
              "onboarding.imm.perms.sub",
              "Let agents see your screen, navigate windows, and click in your apps.",
            )}
          </p>
        </div>

        <div className="imm-perm-list">
          <div className="imm-perm-row">
            <span className="imm-perm-badge imm-perm-badge--a11y" aria-hidden="true">
              <svg width="24" height="24" viewBox="0 0 24 24" fill="none">
                <circle cx="12" cy="12" r="9.2" stroke="currentColor" strokeWidth="1.6" />
                <circle cx="12" cy="7.6" r="1.45" fill="currentColor" />
                <path
                  d="M7.8 10.6c2.6.55 5.8.55 8.4 0M12 10.9v3.2m0 0-1.9 3.6m1.9-3.6 1.9 3.6"
                  stroke="currentColor"
                  strokeWidth="1.65"
                  strokeLinecap="round"
                  strokeLinejoin="round"
                />
              </svg>
            </span>
            <div className="imm-perm-copy">
              <div className="imm-perm-title">
                {tr(strings, "onboarding.computerUse.accessibility", "Accessibility")}
              </div>
              <div className="imm-perm-detail">
                {tr(strings, "onboarding.computerUse.accessibility.line", "Lets agents click and type in your apps")}
              </div>
            </div>
            {state.accessibilityGranted ? (
              <span className="imm-perm-done">
                {tr(strings, "onboarding.button.done", "Done")}
                <svg
                  width="12"
                  height="12"
                  viewBox="0 0 16 16"
                  fill="none"
                  stroke="currentColor"
                  strokeWidth="1.8"
                  strokeLinecap="round"
                  strokeLinejoin="round"
                >
                  <path d="M3.5 8.4L6.6 11.5L12.6 4.8" />
                </svg>
              </span>
            ) : (
              <Button
                bare
                type="button"
                className="imm-perm-allow"
                onMouseEnter={() => send("playCue", { cue: "hover" })}
                onClick={() => send("allowPermission", { pane: "accessibility" })}
              >
                {tr(strings, "onboarding.computerUse.allow", "Allow")}
              </Button>
            )}
          </div>

          <div className="imm-perm-row">
            <span className="imm-perm-badge imm-perm-badge--shot" aria-hidden="true">
              <svg
                width="30"
                height="30"
                viewBox="0 0 32 32"
                fill="none"
                stroke="currentColor"
                strokeWidth="2.1"
                strokeLinecap="round"
                strokeLinejoin="round"
              >
                <path d="M5 11V7.6A2.6 2.6 0 0 1 7.6 5H11" />
                <path d="M21 5h3.4A2.6 2.6 0 0 1 27 7.6V11" />
                <path d="M27 21v3.4A2.6 2.6 0 0 1 24.4 27H21" />
                <path d="M11 27H7.6A2.6 2.6 0 0 1 5 24.4V21" />
                <path
                  d="M10.8 12.8h2l1.1-1.6h4.2l1.1 1.6h2a1.4 1.4 0 0 1 1.4 1.4v6.2a1.4 1.4 0 0 1-1.4 1.4H10.8a1.4 1.4 0 0 1-1.4-1.4v-6.2a1.4 1.4 0 0 1 1.4-1.4Z"
                  fill="currentColor"
                  stroke="none"
                />
                <circle cx="16" cy="17.2" r="2.7" fill="var(--imm-bg-surface)" stroke="none" />
                <circle cx="16" cy="17.2" r="1.45" fill="currentColor" stroke="none" />
              </svg>
            </span>
            <div className="imm-perm-copy">
              <div className="imm-perm-title">{tr(strings, "onboarding.computerUse.screenshots", "Screenshots")}</div>
              <div className="imm-perm-detail">
                {tr(strings, "onboarding.computerUse.screenshots.line", "Lets agents see the window they work in")}
              </div>
            </div>
            {state.screenRecordingGranted ? (
              <span className="imm-perm-done">
                {tr(strings, "onboarding.button.done", "Done")}
                <svg
                  width="12"
                  height="12"
                  viewBox="0 0 16 16"
                  fill="none"
                  stroke="currentColor"
                  strokeWidth="1.8"
                  strokeLinecap="round"
                  strokeLinejoin="round"
                >
                  <path d="M3.5 8.4L6.6 11.5L12.6 4.8" />
                </svg>
              </span>
            ) : (
              <Button
                bare
                type="button"
                className="imm-perm-allow"
                onMouseEnter={() => send("playCue", { cue: "hover" })}
                onClick={() => send("allowPermission", { pane: "screenRecording" })}
              >
                {tr(strings, "onboarding.computerUse.allow", "Allow")}
              </Button>
            )}
          </div>
        </div>

        <HandoffWaitNote state={state} send={send} strings={strings} />

        <div className="imm-perms-actions">
          {state.allPermissionsGranted ? (
            <Button
              bare
              type="button"
              className="imm-primary-full"
              onMouseEnter={() => send("playCue", { cue: "hover" })}
              onClick={() => send("nextStage")}
            >
              <span>{tr(strings, "onboarding.button.continue", "Continue")}</span>
              <span className="imm-enter-cap" aria-hidden="true">
                ↵
              </span>
            </Button>
          ) : (
            <>
              <Button
                bare
                type="button"
                className="imm-primary-full"
                onMouseEnter={() => send("playCue", { cue: "hover" })}
                onClick={() => send("allowNextPermission")}
              >
                {tr(strings, "onboarding.imm.perms.openSettings", "Open Settings")}
              </Button>
              <Button bare type="button" className="imm-quiet-link" onClick={() => send("nextStage")}>
                {tr(strings, "onboarding.computerUse.notNow", "Not Now")}
              </Button>
            </>
          )}
        </div>
      </div>

      <StepDots state={state} send={send} />
    </div>
  );
}

function MobileQRStage({ state, send, strings }: { state: ImmersivePayload; send: SendFn; strings: Strings }) {
  const qrUrl = state.mobileQRURL || "https://cmux.com/ios";
  return (
    <div className="imm-card-stage">
      <div className="imm-glass-card">
        <div className="imm-card-header">
          <img className="imm-card-icon" src={CMUX_DARK_ICON_DATA_URI} alt="cmux" />
          <h1 className="imm-card-title">{tr(strings, "onboarding.imm.mobile.title", "cmux on iPhone")}</h1>
          <p className="imm-card-sub">
            {tr(
              strings,
              "onboarding.imm.mobile.sub",
              "Scan with your iPhone camera to join the cmux TestFlight beta and follow agents away from your desk.",
            )}
          </p>
        </div>

        <div className="imm-row imm-qr-box">
          {state.mobileQRDataURI && (
            <img className="imm-qr-img" src={state.mobileQRDataURI} alt={`QR code for ${qrUrl}`} />
          )}
          <span className="imm-row-detail">{qrUrl.replace(/^https?:\/\//, "")}</span>
        </div>

        <div className="imm-perms-actions">
          <Button
            bare
            type="button"
            className="imm-primary-full"
            onMouseEnter={() => send("playCue", { cue: "hover" })}
            onClick={() => send("nextStage")}
          >
            <span>{tr(strings, "onboarding.button.continue", "Continue")}</span>
            <span className="imm-enter-cap" aria-hidden="true">
              ↵
            </span>
          </Button>
          <Button bare type="button" className="imm-quiet-link" onClick={() => send("nextStage")}>
            {tr(strings, "onboarding.computerUse.notNow", "Not Now")}
          </Button>
        </div>
      </div>

      <StepDots state={state} send={send} />
    </div>
  );
}

const VISIBLE_CLASSIC_PHASES = new Set<ImmersiveClassicImportPayload["phase"]>([
  "available",
  "alreadyImported",
  "importing",
  "done",
  "classicRunning",
  "failed",
]);

function localizedImportKind(strings: Strings, kind: string): string {
  if (kind in IMPORT_KIND_LABELS) {
    const value = localizedKindLabel(strings, kind as ImportDataKind);
    if (value && !value.startsWith("onboarding.")) return value;
  }
  return IMPORT_KIND_LABELS[kind] ?? kind;
}

function localizedCountsLine(strings: Strings, counts: BrowserImportCounts | null | undefined): string {
  if (!counts) return "";
  if (strings.t("onboarding.kind.bookmarks") !== "onboarding.kind.bookmarks") {
    return countsLine(strings, { ...counts, extensions: counts.extensions ?? 0 });
  }
  return formatImmersiveCounts(counts);
}

function ClassicImportCard({
  classic,
  send,
  strings,
}: {
  classic: ImmersiveClassicImportPayload;
  send: SendFn;
  strings: Strings;
}) {
  const { phase, progress, workspaces, settingsOnly, message } = classic;
  const pct = Math.max(0, Math.min(100, Math.round(progress * 100)));
  const doneDetail = settingsOnly
    ? tr(strings, "onboarding.imm.classic.doneSettings", "Classic settings imported")
    : workspaces === 0
      ? message || tr(strings, "onboarding.imm.classic.doneComplete", "Classic import complete")
      : workspaces === 1
        ? tr(strings, "onboarding.imm.classic.doneOne", "Imported 1 workspace and settings")
        : trFormat(
            strings,
            "onboarding.imm.classic.doneMany",
            "Imported %@ workspaces and settings",
            String(workspaces),
          );
  const hasCaveat =
    phase === "done" &&
    workspaces > 0 &&
    Boolean(message) &&
    (message!.includes("Cloud VM") ||
      message!.includes("SSH") ||
      message!.includes("scrollback") ||
      message!.includes("stay in classic"));

  return (
    <div className="imm-classic-card" data-phase={phase}>
      <div className="imm-classic-row">
        <div className="imm-row-left">
          <img className="imm-import-browser-icon" src={CMUX_DARK_ICON_DATA_URI} alt="" />
          <div className="imm-import-row-copy">
            <div className="imm-row-title">cmux Classic</div>
            {phase === "available" && (
              <div className="imm-row-detail">
                {tr(strings, "onboarding.imm.classic.detail", "Workspaces, tabs, splits, groups, settings, and chats")}
              </div>
            )}
            {phase === "importing" && (
              <div className="imm-row-detail">
                {tr(strings, "onboarding.imm.classic.importing", "Importing workspaces and settings…")}
              </div>
            )}
            {phase === "done" && (
              <div className="imm-row-detail" data-ok="true">
                {doneDetail}
              </div>
            )}
            {phase === "alreadyImported" && (
              <div className="imm-row-detail" data-ok="true">
                {tr(strings, "onboarding.imm.classic.alreadyHere", "Workspaces and settings are already here")}
              </div>
            )}
            {phase === "classicRunning" && (
              <div className="imm-row-detail imm-classic-warn">
                {message ||
                  tr(
                    strings,
                    "onboarding.imm.classic.running",
                    "Quit cmux Classic first so its latest session can be imported.",
                  )}
              </div>
            )}
            {phase === "failed" && (
              <div className="imm-row-detail imm-classic-err">
                {message || tr(strings, "onboarding.imm.classic.failed", "Couldn’t import from cmux Classic.")}
              </div>
            )}
          </div>
        </div>

        {phase === "available" ? (
          <Button
            bare
            type="button"
            className="imm-subtle-capsule imm-classic-import-btn"
            onClick={() => send("importClassic")}
          >
            {tr(strings, "onboarding.button.import", "Import")}
          </Button>
        ) : phase === "importing" ? (
          <span className="imm-row-detail">
            {pct > 0 ? `${pct}%` : tr(strings, "onboarding.imm.import.importing", "Importing…")}
          </span>
        ) : phase === "done" ? (
          <span className="imm-status-ok">✓ {tr(strings, "onboarding.button.done", "Done")}</span>
        ) : phase === "alreadyImported" ? (
          <span className="imm-status-ok">✓ {tr(strings, "onboarding.imm.import.imported", "Imported")}</span>
        ) : (
          // retry-prompt-ok: importing cmux Classic opens saved pages, connects SSH hosts, and resumes chats only on explicit person click
          <Button bare type="button" className="imm-subtle-capsule" onClick={() => send("importClassic")}>
            {tr(strings, "onboarding.button.import", "Import")}
          </Button>
        )}
      </div>

      {phase === "available" && (
        <div className="imm-classic-consent">
          {tr(strings, "onboarding.imm.classic.consent", "Opens saved pages, reconnects SSH hosts, and resumes chats.")}
        </div>
      )}
      {hasCaveat && <div className="imm-classic-consent">{message}</div>}
      {phase === "importing" && (
        <div className="imm-classic-progress" aria-hidden="true">
          <div className="imm-classic-progress-fill" style={{ width: `${Math.max(8, pct)}%` }} />
        </div>
      )}
    </div>
  );
}

function ImportStage({ state, send, strings }: { state: ImmersivePayload; send: SendFn; strings: Strings }) {
  const imp = state.importer;
  const classic = state.classicImport ?? null;
  const showClassic = classic != null && VISIBLE_CLASSIC_PHASES.has(classic.phase);
  const classicImporting = classic?.phase === "importing";
  const phase = imp?.phase ?? "detecting";
  const rows = (imp?.rows ?? []).filter(isActualWebBrowserRow);
  const darkTemplateSrcs = useDarkTemplateIcons(rows);
  const canStart = Boolean(state.importerCanStart);
  const isFinished = phase === "finished";
  const isImporting = phase === "importing";
  const isDetecting = phase === "detecting" || phase === "idle";
  const access = phase === "explainingAccess" ? (imp?.access ?? null) : null;
  const consent = phase === "confirmingPasswords" ? (imp?.consent ?? null) : null;
  const summaryText = isFinished ? localizedCountsLine(strings, imp?.summary?.counts) : "";

  const actions = (
    <>
      <HandoffWaitNote state={state} send={send} strings={strings} />
      <div className="imm-perms-actions">
        {access ? (
          <>
            <Button
              bare
              type="button"
              className="imm-primary-full"
              disabled={access.requesting}
              onMouseEnter={() => send("playCue", { cue: "hover" })}
              onClick={() => send("importStart")}
            >
              <span>
                {access.requesting
                  ? tr(strings, "onboarding.imm.import.waitingFolder", "Waiting for folder…")
                  : tr(strings, "onboarding.button.continue", "Continue")}
              </span>
              {!access.requesting && (
                <span className="imm-enter-cap" aria-hidden="true">
                  ↵
                </span>
              )}
            </Button>
            <Button
              bare
              type="button"
              className="imm-quiet-link"
              disabled={access.requesting}
              onClick={() => send("importBackFromExplainer")}
            >
              {tr(strings, "onboarding.imm.import.backToBrowsers", "Back to browsers")}
            </Button>
          </>
        ) : consent ? (
          <>
            <Button
              bare
              type="button"
              className="imm-primary-full"
              disabled={consent.authorizing || !canStart}
              onMouseEnter={() => send("playCue", { cue: "hover" })}
              onClick={() => send("importStart")}
            >
              <span>
                {consent.authorizing
                  ? tr(strings, "onboarding.imm.import.authorizing", "Authorizing…")
                  : tr(strings, "onboarding.button.beginImporting", "Begin Importing")}
              </span>
              {!consent.authorizing && (
                <span className="imm-enter-cap" aria-hidden="true">
                  ↵
                </span>
              )}
            </Button>
            <Button
              bare
              type="button"
              className="imm-quiet-link"
              disabled={consent.authorizing}
              onClick={() => send("importBackFromExplainer")}
            >
              {tr(strings, "onboarding.imm.import.backToBrowsers", "Back to browsers")}
            </Button>
          </>
        ) : canStart && !isFinished ? (
          <>
            <Button
              bare
              type="button"
              className="imm-primary-full"
              disabled={isDetecting || isImporting || classicImporting}
              onMouseEnter={() => send("playCue", { cue: "hover" })}
              onClick={() => send("importStart")}
            >
              <span>
                {classicImporting
                  ? tr(strings, "onboarding.imm.classic.importingBtn", "Importing cmux Classic…")
                  : isImporting
                    ? tr(strings, "onboarding.imm.import.importing", "Importing…")
                    : tr(strings, "onboarding.imm.import.selectedBtn", "Import Selected")}
              </span>
              {!isImporting && !classicImporting && (
                <span className="imm-enter-cap" aria-hidden="true">
                  ↵
                </span>
              )}
            </Button>
            <div className="imm-import-footer-links">
              <Button
                bare
                type="button"
                className="imm-quiet-link"
                disabled={classicImporting}
                onClick={() => send("importFromFiles")}
              >
                {tr(strings, "onboarding.imm.import.fromFiles", "Import from Files…")}
              </Button>
              <span className="imm-import-link-sep" aria-hidden="true">
                ·
              </span>
              <Button
                bare
                type="button"
                className="imm-quiet-link"
                disabled={classicImporting}
                onClick={() => send("nextStage")}
              >
                {classic?.phase === "done"
                  ? tr(strings, "onboarding.button.continue", "Continue")
                  : tr(strings, "onboarding.imm.import.skipForNow", "Skip for now")}
              </Button>
            </div>
          </>
        ) : (
          <>
            <Button
              bare
              type="button"
              className="imm-primary-full"
              disabled={isDetecting || classicImporting}
              onMouseEnter={() => send("playCue", { cue: "hover" })}
              onClick={() => send("nextStage")}
            >
              <span>
                {classicImporting
                  ? tr(strings, "onboarding.imm.classic.importingBtn", "Importing cmux Classic…")
                  : isDetecting
                    ? tr(strings, "onboarding.imm.import.checkingBtn", "Checking Browsers…")
                    : tr(strings, "onboarding.button.continue", "Continue")}
              </span>
              {!isDetecting && !classicImporting && (
                <span className="imm-enter-cap" aria-hidden="true">
                  ↵
                </span>
              )}
            </Button>
            {!isFinished && (
              <Button
                bare
                type="button"
                className="imm-quiet-link"
                disabled={classicImporting}
                onClick={() => send("importFromFiles")}
              >
                {tr(strings, "onboarding.imm.import.fromFiles", "Import from Files…")}
              </Button>
            )}
          </>
        )}
      </div>
    </>
  );

  return (
    <div className="imm-card-stage">
      <div className="imm-glass-card imm-import-card">
        <BrowserImportView
          importer={imp}
          rows={rows}
          variant="immersive"
          fallbackIcon={CMUX_DARK_ICON_DATA_URI}
          darkTemplateSrcs={darkTemplateSrcs}
          beforeList={
            showClassic && classic ? <ClassicImportCard classic={classic} send={send} strings={strings} /> : undefined
          }
          hideEmptyList={showClassic && rows.length === 0 && !isDetecting}
          actions={actions}
          labels={{
            title: showClassic
              ? tr(strings, "onboarding.imm.import.titleWithClassic", "Import Your Data")
              : tr(strings, "onboarding.imm.import.title", "Import Browser Data"),
            subtitle: showClassic
              ? tr(
                  strings,
                  "onboarding.imm.import.subWithClassic",
                  "Bring your cmux Classic workspaces, settings, and browser data into cmux 2.0.",
                )
              : tr(
                  strings,
                  "onboarding.imm.import.sub",
                  "Bring your history, bookmarks, extensions, and sign-ins into cmux's built-in browser.",
                ),
            notSearched: tr(strings, "onboarding.imm.import.checking", "Checking installed browsers…"),
            checking: tr(strings, "onboarding.imm.import.checking", "Checking installed browsers…"),
            emptyTitle: tr(strings, "onboarding.imm.import.emptyTitle", "No browser profiles detected"),
            emptyDetail: tr(
              strings,
              "onboarding.imm.import.emptyDetail",
              "You can import exported bookmarks or history files anytime.",
            ),
            folderAccessNeeded: tr(strings, "onboarding.imm.import.folderNeeded", "Folder access needed"),
            allowAccess: tr(strings, "onboarding.access.allow", "Allow Access…"),
            needsFullDiskAccess: tr(strings, "onboarding.import.fda.subtitle", "Needs Full Disk Access"),
            openSystemSettings: tr(strings, "onboarding.imm.perms.openSettings", "Open Settings"),
            defaultProfile: tr(strings, "onboarding.imm.import.defaultProfile", "Default profile"),
            done: tr(strings, "onboarding.button.done", "Done"),
            importing: tr(strings, "onboarding.imm.import.importing", "Importing…"),
            waiting: tr(strings, "onboarding.import.waiting", "Waiting"),
            failed: tr(strings, "onboarding.imm.import.failed", "Failed"),
            keepInSyncTitle: tr(strings, "onboarding.import.keepInSync", "Keep history in sync"),
            keepInSyncDetail: tr(
              strings,
              "onboarding.imm.import.keepInSyncDetail",
              "Automatically mirror new browser history into cmux.",
            ),
            accessTitle: (browserName) =>
              trFormat(strings, "onboarding.access.title", "Allow access to %@", browserName),
            accessHow: (browserName) =>
              trFormat(
                strings,
                "onboarding.access.how",
                "To import from %@, give cmux access to its profile folder:",
                browserName,
              ),
            accessNotGranted: (folder) =>
              trFormat(
                strings,
                "onboarding.access.notGranted",
                "cmux didn’t get access. Choose %@ in the file picker.",
                folder,
              ),
            consentTitle: tr(strings, "onboarding.imm.import.consentTitle", "Unlock Saved Passwords"),
            consentLine: (keychainItems, includesFirefox) =>
              strings.t("onboarding.unlock.line") !== "onboarding.unlock.line"
                ? keychainLine(strings, keychainItems, includesFirefox)
                : `macOS Keychain will ask permission to read ${
                    keychainItems.length > 0 ? keychainItems.join(", ") : "your browser passwords"
                  }${includesFirefox ? " (and Firefox logins)" : ""}.`,
            consentDenied: tr(
              strings,
              "onboarding.imm.import.consentDenied",
              "Keychain authorization was canceled. You can retry or skip passwords.",
            ),
            skipPasswords: tr(strings, "onboarding.button.importWithoutPasswords", "Import Without Passwords"),
            passwordsCSV: tr(strings, "onboarding.import.passwordsCSV", "Import Passwords from CSV…"),
            kindLabel: (kind) => localizedImportKind(strings, kind),
            rowDetail: (row, needsFDA) => {
              const rowState = row.state?.kind ?? "idle";
              const text =
                rowState === "done"
                  ? localizedCountsLine(strings, row.state?.counts) ||
                    tr(strings, "onboarding.imm.import.imported", "Imported")
                  : rowState === "importing"
                    ? row.state?.dataKind
                      ? trFormat(
                          strings,
                          "onboarding.import.express.importing",
                          "Importing %@…",
                          localizedImportKind(strings, row.state.dataKind),
                        )
                      : tr(strings, "onboarding.imm.import.importing", "Importing…")
                    : rowState === "waiting"
                      ? tr(strings, "onboarding.import.waiting", "Waiting")
                      : rowState === "failed"
                        ? row.state?.reason || tr(strings, "onboarding.import.rowFailed", "Couldn’t read")
                        : needsFDA
                          ? tr(strings, "onboarding.import.fda.subtitle", "Needs Full Disk Access")
                          : row.profileName || tr(strings, "onboarding.imm.import.defaultProfile", "Default profile");
              return { text, tooltip: rowState === "failed" ? (row.state?.reason ?? null) : null };
            },
            summaryLine: () =>
              summaryText
                ? trFormat(strings, "onboarding.import.imported", "Imported: %@.", summaryText)
                : tr(strings, "onboarding.imm.import.complete", "Browser import complete."),
            importFromBrowserAria: (browserName) =>
              trFormat(strings, "onboarding.import.express.lead", "Bring over your browsing from %@.", browserName),
            dataGroupAria: tr(strings, "onboarding.imm.import.dataGroupAria", "Data to import"),
          }}
          handlers={{
            onToggleProfile: (id) => send("importToggleProfile", { id }),
            onToggleKind: (kind) => send("importToggleKind", { kind }),
            onToggleKeepInSync: () => send("importToggleKeepInSync"),
            onAskAccess: (browser) => send("importAskAccess", { browser }),
            onOpenFullDiskAccess: () => send("importOpenFullDiskAccess"),
            onSkipPasswords: () => send("importSkipPasswords"),
            onPasswordsCSV: () => send("importPasswordsCSV"),
          }}
        />
      </div>

      <StepDots state={state} send={send} />
    </div>
  );
}

function AgentsFirstMiniUI() {
  return (
    <div className="imm-wf-preview imm-wf-preview--agents" aria-hidden="true">
      <img className="imm-wf-real-img" src={realWorkflowAgentsImg} alt="" draggable={false} />
    </div>
  );
}

function TerminalFirstMiniUI() {
  return (
    <div className="imm-wf-preview imm-wf-preview--terminal" aria-hidden="true">
      <img className="imm-wf-real-img" src={realWorkflowTerminalImg} alt="" draggable={false} />
    </div>
  );
}

const DEFAULT_CHROME_STYLES: ReadonlyArray<{ id: string; name: string }> = [
  { id: "flat", name: "Flat" },
  { id: "shell", name: "Shell" },
  { id: "connected-tab-sheet", name: "Tab sheet" },
];

function ChromeStyleIcon({ id }: { id: string }) {
  if (id === "shell") {
    return (
      <svg className="imm-chrome-icon" width="15" height="12" viewBox="0 0 15 12" fill="none" aria-hidden="true">
        <rect
          x="1"
          y="1"
          width="13"
          height="10"
          rx="2.1"
          stroke="currentColor"
          strokeWidth="1.2"
          strokeOpacity="0.58"
        />
        <rect
          x="4.6"
          y="2.75"
          width="7.65"
          height="6.5"
          rx="1.25"
          fill="currentColor"
          fillOpacity="0.16"
          stroke="currentColor"
          strokeWidth="1.2"
        />
      </svg>
    );
  }
  if (id === "connected-tab-sheet") {
    return (
      <svg className="imm-chrome-icon" width="15" height="12" viewBox="0 0 15 12" fill="none" aria-hidden="true">
        <rect x="1" y="1" width="13" height="10" rx="2" stroke="currentColor" strokeWidth="1.2" strokeOpacity="0.58" />
        <path
          d="M4.8 3.25C4.8 2.75 5.2 2.35 5.7 2.35H7.55C8.05 2.35 8.45 2.75 8.45 3.25V3.6C8.45 4.05 8.8 4.4 9.25 4.4H11.15C11.73 4.4 12.2 4.87 12.2 5.45V8.35C12.2 8.93 11.73 9.4 11.15 9.4H5.85C5.27 9.4 4.8 8.93 4.8 8.35V3.25Z"
          fill="currentColor"
          fillOpacity="0.16"
          stroke="currentColor"
          strokeWidth="1.15"
          strokeLinejoin="round"
        />
      </svg>
    );
  }
  return (
    <svg className="imm-chrome-icon" width="15" height="12" viewBox="0 0 15 12" fill="none" aria-hidden="true">
      <rect x="1" y="1" width="13" height="10" rx="1.6" stroke="currentColor" strokeWidth="1.25" />
      <path d="M5 1V11" stroke="currentColor" strokeWidth="1.2" />
      <path d="M5 4.25H14" stroke="currentColor" strokeWidth="1.15" />
    </svg>
  );
}

const BACKDROP_NAME_KEYS: Record<string, string> = {
  "dahl-dresden-moonlight": "onboarding.imm.yours.bg.moonlight",
  "roerich-himalayas": "onboarding.imm.yours.bg.himalayas",
  "van-gogh-starry-night": "onboarding.imm.yours.bg.starryNight",
  "friedrich-forest-moonlight": "onboarding.imm.yours.bg.forest",
  "el-greco-view-of-toledo": "onboarding.imm.yours.bg.toledo",
};

function localizedChromeStyleName(strings: Strings, style: { id: string; name: string }): string {
  if (style.id === "flat") return tr(strings, "onboarding.imm.yours.style.flat", "Flat");
  if (style.id === "shell") return tr(strings, "onboarding.imm.yours.style.shell", "Shell");
  if (style.id === "connected-tab-sheet") return tr(strings, "onboarding.imm.yours.style.tabSheet", "Tab sheet");
  return style.name;
}

function localizedDensityName(strings: Strings, density: { id: string; name: string }): string {
  const id = density.id.toLowerCase();
  if (id === "compact") return tr(strings, "onboarding.imm.yours.density.compact", "Compact");
  if (id === "cozy" || id === "default" || id === "standard") {
    return tr(strings, "onboarding.imm.yours.density.standard", "Standard");
  }
  if (id === "comfortable") return tr(strings, "onboarding.imm.yours.density.comfortable", "Comfortable");
  return density.name === "Default" ? tr(strings, "onboarding.imm.yours.density.standard", "Standard") : density.name;
}

function localizedBackdropName(strings: Strings, bg: { id?: string | null; name: string }): string {
  if (!bg.id) return tr(strings, "onboarding.makeItYours.background.none", "None");
  const key = BACKDROP_NAME_KEYS[bg.id];
  return key ? tr(strings, key, bg.name) : bg.name;
}

function PersonalizeStage({ state, send, strings }: { state: ImmersivePayload; send: SendFn; strings: Strings }) {
  const activeBg = state.backgrounds.find((bg) => (bg.id ?? null) === (state.background ?? null));
  const activeBackgroundName = activeBg
    ? localizedBackdropName(strings, activeBg)
    : tr(strings, "onboarding.makeItYours.background.none", "None");
  const visibleChromeStyles =
    state.chromeStyles && state.chromeStyles.length > 0 ? state.chromeStyles : DEFAULT_CHROME_STYLES;
  const activeChromeStyle = state.chromeStyle || "flat";
  const coreDensityIds = new Set(["compact", "cozy", "default", "standard", "comfortable"]);
  const filteredDensities = state.densities.filter((d) => coreDensityIds.has(d.id.toLowerCase()));
  const visibleDensities = filteredDensities.length >= 2 ? filteredDensities : state.densities;

  const densityBodyPoints = DENSITY_BODY_POINTS[state.density] ?? DENSITY_BODY_POINTS.cozy;
  const sizeChoices = textSizeChoices(densityBodyPoints);
  const activeSizeStep = checkedStep(state.textSize ?? null, densityBodyPoints);
  const activeSizeIndex = Math.max(
    0,
    sizeChoices.findIndex((c) => c.step === (activeSizeStep ?? "default")),
  );
  const displayPoints =
    typeof state.textSize === "number"
      ? Math.round(state.textSize)
      : Math.round(samplePoints(sizeChoices[activeSizeIndex], densityBodyPoints));
  const selectSizeByIndex = (idx: number) => {
    const clamped = Math.max(0, Math.min(sizeChoices.length - 1, idx));
    const choice = sizeChoices[clamped];
    if (!choice) return;
    send("setTextSize", { points: choice.points });
  };

  const [panelHidden, setPanelHidden] = useState(false);
  const [dragOffset, setDragOffset] = useState({ x: 0, y: 0 });
  const [isDragging, setIsDragging] = useState(false);
  const [growDir, setGrowDir] = useState<"down" | "up">("down");

  const anchorRef = useRef<HTMLDivElement | null>(null);
  const panelRef = useRef<HTMLDivElement | null>(null);
  const bodyContentRef = useRef<HTMLDivElement | null>(null);
  const dragOffsetRef = useRef(dragOffset);
  dragOffsetRef.current = dragOffset;
  const panelHiddenRef = useRef(panelHidden);
  panelHiddenRef.current = panelHidden;

  const dragStateRef = useRef<{
    pointerId: number;
    startX: number;
    startY: number;
    originX: number;
    originY: number;
    minX: number;
    maxX: number;
    minY: number;
    maxY: number;
    moved: boolean;
    fromHeader: boolean;
    previewNotified: boolean;
  } | null>(null);

  const prepareExpandInPlace = () => {
    const anchor = anchorRef.current;
    if (!anchor) return;
    const barRect = anchor.getBoundingClientRect();
    const expandedW = Math.min(600, window.innerWidth - 48);
    const bodyH = bodyContentRef.current?.scrollHeight || 536;
    const margin = 14;
    const topLimit = Math.max(margin, state.safeInsets.top + 8);
    const bottomLimit = window.innerHeight - Math.max(58, state.safeInsets.bottom + 52);
    const spaceBelow = bottomLimit - barRect.bottom;
    const spaceAbove = barRect.top - topLimit;

    // Keep the expanded 600px panel inside left/right viewport margins when expanding from a corner-dragged header.
    const centerX = barRect.left + barRect.width / 2;
    let dx = 0;
    if (centerX - expandedW / 2 < margin) {
      dx = margin - (centerX - expandedW / 2);
    } else if (centerX + expandedW / 2 > window.innerWidth - margin) {
      dx = window.innerWidth - margin - (centerX + expandedW / 2);
    }

    let nextDir: "down" | "up" = "down";
    let dy = 0;
    if (spaceBelow >= bodyH) {
      nextDir = "down";
    } else if (spaceAbove >= bodyH) {
      nextDir = "up";
    } else {
      nextDir = spaceBelow >= spaceAbove ? "down" : "up";
      dy = nextDir === "down" ? -(bodyH - spaceBelow) : bodyH - spaceAbove;
    }

    setGrowDir(nextDir);
    if (Math.abs(dx) > 1 || Math.abs(dy) > 1) {
      setDragOffset((prev) => ({
        x: Math.round(prev.x + dx),
        y: Math.round(prev.y + dy),
      }));
    }
  };

  const handleTogglePanel = (nextHidden?: boolean) => {
    const current = panelHiddenRef.current;
    const target = nextHidden ?? !current;
    if (target === current) return;
    if (target) {
      send("setPersonalizePreviewOpen", { open: true });
    } else {
      prepareExpandInPlace();
    }
    setPanelHidden(target);
    send("playCue", { cue: "interact" });
  };

  const handleToggleRef = useRef(handleTogglePanel);
  handleToggleRef.current = handleTogglePanel;

  useEffect(() => {
    const w = window as { __cmuxPersonalizeToggle?: () => void };
    w.__cmuxPersonalizeToggle = () => handleToggleRef.current();
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key !== "Escape") return;
      e.preventDefault();
      e.stopPropagation();
      handleToggleRef.current();
    };
    window.addEventListener("keydown", onKeyDown, true);
    return () => {
      delete w.__cmuxPersonalizeToggle;
      window.removeEventListener("keydown", onKeyDown, true);
    };
  }, []);

  const recenterPanel = () => {
    setDragOffset({ x: 0, y: 0 });
    setGrowDir("down");
    send("playCue", { cue: "interact" });
  };

  const beginDrag = (e: React.PointerEvent<HTMLDivElement>, fromHeader: boolean) => {
    if (e.button !== 0) return;
    if ((e.target as HTMLElement | null)?.closest("button, input, a, [role='radio']")) return;
    const panel = panelRef.current;
    if (!panel) return;
    const rect = panel.getBoundingClientRect();
    const cur = dragOffsetRef.current;
    const baseLeft = rect.left - cur.x;
    const baseTop = rect.top - cur.y;
    const margin = 14;
    const minX = margin - baseLeft;
    const maxX = Math.max(minX, window.innerWidth - margin - rect.width - baseLeft);
    const minY = Math.max(margin, state.safeInsets.top + 8) - baseTop;
    const bottomPad = panelHiddenRef.current
      ? Math.max(96, state.safeInsets.bottom + 88)
      : Math.max(52, state.safeInsets.bottom + 46);
    const maxY = Math.max(minY, window.innerHeight - bottomPad - rect.height - baseTop);
    dragStateRef.current = {
      pointerId: e.pointerId,
      startX: e.clientX,
      startY: e.clientY,
      originX: cur.x,
      originY: cur.y,
      minX,
      maxX,
      minY,
      maxY,
      moved: false,
      fromHeader,
      previewNotified: Math.abs(cur.x) > 12 || Math.abs(cur.y) > 12,
    };
    e.currentTarget.setPointerCapture(e.pointerId);
  };

  const moveDrag = (e: React.PointerEvent<HTMLDivElement>) => {
    const drag = dragStateRef.current;
    if (!drag || drag.pointerId !== e.pointerId) return;
    const dx = e.clientX - drag.startX;
    const dy = e.clientY - drag.startY;
    if (!drag.moved && Math.hypot(dx, dy) >= 5) {
      drag.moved = true;
      setIsDragging(true);
    }
    if (!drag.moved) return;
    const nextX = Math.max(drag.minX, Math.min(drag.maxX, drag.originX + dx));
    const nextY = Math.max(drag.minY, Math.min(drag.maxY, drag.originY + dy));
    setDragOffset({ x: nextX, y: nextY });
    if (!drag.previewNotified && (Math.abs(nextX) > 12 || Math.abs(nextY) > 12)) {
      drag.previewNotified = true;
      send("setPersonalizePreviewOpen", { open: true });
    }
  };

  const endDrag = (e: React.PointerEvent<HTMLDivElement>) => {
    const drag = dragStateRef.current;
    if (!drag || drag.pointerId !== e.pointerId) return;
    const wasDrag = drag.moved;
    const fromHeader = drag.fromHeader;
    dragStateRef.current = null;
    setIsDragging(false);
    try {
      e.currentTarget.releasePointerCapture(e.pointerId);
    } catch {
      // ignore if already released
    }
    if (fromHeader && !wasDrag) {
      handleTogglePanel();
    }
  };

  return (
    <div
      className="imm-card-stage imm-yours-stage"
      data-panel-hidden={panelHidden}
      onPointerDown={(e) => {
        if (!panelHidden && e.target === e.currentTarget) {
          handleTogglePanel(true);
        }
      }}
    >
      <div
        ref={anchorRef}
        className="imm-yours-anchor"
        data-open={!panelHidden}
        data-grow={growDir}
        data-dragging={isDragging}
        style={{ transform: `translate3d(${dragOffset.x}px, ${dragOffset.y}px, 0)` }}
      >
        <div
          ref={panelRef}
          className="imm-glass-card imm-yours-panel"
          data-open={!panelHidden}
          data-grow={growDir}
          data-dragging={isDragging}
          onPointerDown={(e) => beginDrag(e, false)}
          onPointerMove={moveDrag}
          onPointerUp={endDrag}
          onPointerCancel={endDrag}
        >
          {/* tooltip-allow: tells how to use the handle (click to open or hide, drag to move) */}
          <Tooltip
            label={
              panelHidden
                ? tr(
                    strings,
                    "onboarding.imm.yours.tooltipClosed",
                    "Click to expand · Drag to move · Double-click to recenter",
                  )
                : tr(strings, "onboarding.imm.yours.tooltipOpen", "Click to collapse & preview cmux · Drag to move")
            }
          >
            <div
              className="imm-yours-bar"
              data-open={!panelHidden}
              data-dragging={isDragging}
              onPointerDown={(e) => {
                e.stopPropagation();
                beginDrag(e, true);
              }}
              onPointerMove={moveDrag}
              onPointerUp={endDrag}
              onPointerCancel={endDrag}
              onDoubleClick={(e) => {
                e.stopPropagation();
                recenterPanel();
              }}
            >
              <div className="imm-yours-bar-left">
                <span className="imm-yours-bar-grip" aria-hidden="true">
                  <svg width="8" height="12" viewBox="0 0 8 12" fill="none">
                    <circle cx="2" cy="2" r="1.05" fill="currentColor" />
                    <circle cx="6" cy="2" r="1.05" fill="currentColor" />
                    <circle cx="2" cy="6" r="1.05" fill="currentColor" />
                    <circle cx="6" cy="6" r="1.05" fill="currentColor" />
                    <circle cx="2" cy="10" r="1.05" fill="currentColor" />
                    <circle cx="6" cy="10" r="1.05" fill="currentColor" />
                  </svg>
                </span>
                <div className="imm-yours-bar-titles">
                  <h1 className="imm-yours-title">{tr(strings, "onboarding.imm.yours.title", "Make cmux yours")}</h1>
                  <span className="imm-yours-drag-hint">
                    {tr(strings, "onboarding.imm.yours.dragHint", "Drag to move this panel")}
                  </span>
                </div>
              </div>

              <div className="imm-yours-bar-right">
                <Button
                  bare
                  type="button"
                  className="imm-yours-collapse-btn"
                  data-open={!panelHidden}
                  aria-expanded={!panelHidden}
                  aria-label={panelHidden ? "Expand Make cmux yours" : "Collapse Make cmux yours"}
                  onClick={(e) => {
                    e.stopPropagation();
                    handleTogglePanel();
                  }}
                >
                  {!panelHidden && (
                    <span className="imm-yours-collapse-label">
                      {tr(strings, "onboarding.imm.yours.preview", "Preview")}
                    </span>
                  )}
                  <svg
                    className="imm-yours-bar-chev"
                    width="12"
                    height="12"
                    viewBox="0 0 12 12"
                    fill="none"
                    aria-hidden="true"
                  >
                    <path
                      d="M2.5 4.5L6 8L9.5 4.5"
                      stroke="currentColor"
                      strokeWidth="1.5"
                      strokeLinecap="round"
                      strokeLinejoin="round"
                    />
                  </svg>
                </Button>
              </div>
            </div>
          </Tooltip>

          <div
            className="imm-yours-body-clip"
            data-open={!panelHidden}
            aria-hidden={panelHidden}
            inert={panelHidden || undefined}
          >
            <div className="imm-yours-body-inner">
              <div ref={bodyContentRef} className="imm-yours-body-content" data-open={!panelHidden} data-grow={growDir}>
                <div className="imm-yours-section">
                  <div className="imm-yours-label">{tr(strings, "onboarding.imm.yours.workflow", "Workflow")}</div>
                  <div className="imm-wf-grid">
                    <Button
                      bare
                      type="button"
                      className="imm-wf-card"
                      data-active={state.workStyle === "gui"}
                      tabIndex={panelHidden ? -1 : 0}
                      onClick={() => send("setWorkStyle", { value: "gui" })}
                    >
                      <AgentsFirstMiniUI />
                      <div className="imm-wf-copy">
                        <div className="imm-wf-name">
                          {tr(strings, "onboarding.makeItYours.work.gui", "Agents First")}
                        </div>
                        <div className="imm-wf-desc">
                          {tr(
                            strings,
                            "onboarding.imm.yours.agentsDesc",
                            "⌘T opens the composer for agents, commands, and URLs",
                          )}
                        </div>
                      </div>
                    </Button>
                    <Button
                      bare
                      type="button"
                      className="imm-wf-card"
                      data-active={state.workStyle === "terminal"}
                      tabIndex={panelHidden ? -1 : 0}
                      onClick={() => send("setWorkStyle", { value: "terminal" })}
                    >
                      <TerminalFirstMiniUI />
                      <div className="imm-wf-copy">
                        <div className="imm-wf-name">
                          {tr(strings, "onboarding.makeItYours.work.terminal", "Terminal First")}
                        </div>
                        <div className="imm-wf-desc">
                          {tr(
                            strings,
                            "onboarding.imm.yours.terminalDesc",
                            "⌘T opens a terminal shell for commands and CLI agents",
                          )}
                        </div>
                      </div>
                    </Button>
                  </div>
                </div>

                <div className="imm-yours-divider" />
                <div className="imm-yours-inline-row">
                  <div className="imm-yours-label">
                    {tr(strings, "onboarding.imm.yours.windowStyle", "Window style")}
                  </div>
                  <div
                    className="imm-seg-control"
                    role="radiogroup"
                    aria-label={tr(strings, "onboarding.imm.yours.windowStyle", "Window style")}
                  >
                    {visibleChromeStyles.map((style) => (
                      <Button
                        bare
                        key={style.id}
                        type="button"
                        role="radio"
                        aria-checked={activeChromeStyle === style.id}
                        className="imm-seg-btn"
                        data-active={activeChromeStyle === style.id}
                        tabIndex={panelHidden ? -1 : 0}
                        onClick={() => send("setChromeStyle", { value: style.id })}
                      >
                        <ChromeStyleIcon id={style.id} />
                        <span>{localizedChromeStyleName(strings, style)}</span>
                      </Button>
                    ))}
                  </div>
                </div>

                {visibleDensities.length > 0 && (
                  <>
                    <div className="imm-yours-divider" />
                    <div className="imm-yours-inline-row">
                      <div className="imm-yours-label">
                        {tr(strings, "onboarding.makeItYours.density.label", "Density")}
                      </div>
                      <div
                        className="imm-seg-control"
                        role="radiogroup"
                        aria-label={tr(strings, "onboarding.makeItYours.density.label", "Density")}
                      >
                        {visibleDensities.map((d) => (
                          <Button
                            bare
                            key={d.id}
                            type="button"
                            role="radio"
                            aria-checked={state.density === d.id}
                            className="imm-seg-btn"
                            data-active={state.density === d.id}
                            tabIndex={panelHidden ? -1 : 0}
                            onClick={() => send("setDensity", { value: d.id })}
                          >
                            {localizedDensityName(strings, d)}
                          </Button>
                        ))}
                      </div>
                    </div>
                  </>
                )}

                <div className="imm-yours-inline-row">
                  <div className="imm-yours-label">{tr(strings, "onboarding.imm.yours.textSize", "Text size")}</div>
                  <div className="imm-textsize-slider-wrap">
                    <Button
                      bare
                      type="button"
                      className="imm-textsize-a imm-textsize-a--sm"
                      aria-label="Smaller text size"
                      disabled={activeSizeIndex <= 0}
                      tabIndex={panelHidden ? -1 : 0}
                      onClick={() => selectSizeByIndex(activeSizeIndex - 1)}
                    >
                      A
                    </Button>
                    <div className="imm-textsize-track">
                      <div className="imm-textsize-rail" aria-hidden="true" />
                      <div className="imm-textsize-ticks" aria-hidden="true">
                        {sizeChoices.map((choice, idx) => (
                          <span key={choice.step} className="imm-textsize-tick" data-active={idx === activeSizeIndex} />
                        ))}
                      </div>
                      <div
                        className="imm-textsize-thumb"
                        aria-hidden="true"
                        style={{ left: `${(activeSizeIndex / Math.max(1, sizeChoices.length - 1)) * 100}%` }}
                      />
                      <input
                        type="range"
                        className="imm-textsize-input"
                        aria-label={tr(strings, "onboarding.imm.yours.textSize", "Text size")}
                        aria-valuetext={`${displayPoints} pt`}
                        min={0}
                        max={sizeChoices.length - 1}
                        step={1}
                        value={activeSizeIndex}
                        tabIndex={panelHidden ? -1 : 0}
                        onChange={(e) => selectSizeByIndex(Number(e.target.value))}
                      />
                    </div>
                    <Button
                      bare
                      type="button"
                      className="imm-textsize-a imm-textsize-a--lg"
                      aria-label="Larger text size"
                      disabled={activeSizeIndex >= sizeChoices.length - 1}
                      tabIndex={panelHidden ? -1 : 0}
                      onClick={() => selectSizeByIndex(activeSizeIndex + 1)}
                    >
                      A
                    </Button>
                    <span className="imm-textsize-pt" dir="ltr">
                      {displayPoints} pt
                    </span>
                  </div>
                </div>

                <div className="imm-yours-divider" />

                <div className="imm-yours-section">
                  <div className="imm-yours-bg-head">
                    <div className="imm-yours-label" style={{ marginBottom: 0 }}>
                      {tr(strings, "onboarding.makeItYours.background.label", "Background")}
                    </div>
                    <div className="imm-yours-bg-current">{activeBackgroundName}</div>
                  </div>
                  <div className="imm-bg-strip">
                    {state.backgrounds.map((bg) => {
                      const active = (bg.id ?? null) === (state.background ?? null);
                      const bgLabel = localizedBackdropName(strings, bg);
                      return (
                        <Tooltip
                          key={bg.name}
                          /* tooltip-allow: a tile shows its picture, not its name */ label={bgLabel}
                        >
                          <Button
                            bare
                            type="button"
                            className="imm-bg-tile-btn"
                            data-active={active}
                            tabIndex={panelHidden ? -1 : 0}
                            onClick={() => send("setBackground", { value: bg.id ?? "" })}
                          >
                            <span className="imm-bg-tile">
                              {bg.preview ? (
                                <img src={bg.preview} alt={bgLabel} />
                              ) : (
                                <span className="imm-bg-none-label">
                                  {tr(strings, "onboarding.makeItYours.background.none", "None")}
                                </span>
                              )}
                            </span>
                            <span className="imm-bg-dot" />
                          </Button>
                        </Tooltip>
                      );
                    })}
                  </div>
                </div>

                <div className="imm-yours-actions">
                  <Button
                    bare
                    type="button"
                    className="imm-primary-full"
                    tabIndex={panelHidden ? -1 : 0}
                    onMouseEnter={() => send("playCue", { cue: "hover" })}
                    onClick={() => send("nextStage")}
                  >
                    <span>{tr(strings, "onboarding.button.continue", "Continue")}</span>
                    <span className="imm-enter-cap" aria-hidden="true">
                      ↵
                    </span>
                  </Button>
                  <Button
                    bare
                    type="button"
                    className="imm-quiet-link"
                    tabIndex={panelHidden ? -1 : 0}
                    onClick={() => send("resetMakeItYours")}
                  >
                    {tr(strings, "onboarding.imm.yours.reset", "Reset to Defaults")}
                  </Button>
                </div>
              </div>
            </div>
          </div>
        </div>
      </div>

      <div className="imm-yours-bottom">
        <Button
          bare
          type="button"
          className="imm-primary-pill imm-tour-next imm-yours-bottom-next"
          data-visible={panelHidden}
          tabIndex={panelHidden ? 0 : -1}
          aria-hidden={!panelHidden}
          onMouseEnter={() => send("playCue", { cue: "hover" })}
          onClick={() => send("nextStage")}
        >
          <span>{tr(strings, "onboarding.button.continue", "Continue")}</span>
          <span className="imm-enter-cap" aria-hidden="true">
            ↵
          </span>
        </Button>
        <StepDots state={state} send={send} />
      </div>
    </div>
  );
}

const ONBOARDING_PLANS = [
  {
    id: "next_plus",
    shortName: "Plus",
    price: "$10",
    taglineKey: "onboarding.imm.plans.plus.tagline",
    taglineFallback: "Everyday cloud chats on fast isolated VMs.",
    compute: "4 vCPU, 16 GB RAM",
    disk: "64 GB disk per VM",
    machinesKey: "onboarding.imm.plans.machines.one",
    machinesFallback: "Up to 1 active machine",
    popular: false,
  },
  {
    id: "next_pro",
    shortName: "Pro",
    price: "$50",
    taglineKey: "onboarding.imm.plans.pro.tagline",
    taglineFallback: "Larger repos, parallel builds, and faster agents.",
    compute: "8 vCPU, 32 GB RAM",
    disk: "128 GB disk per VM",
    machinesKey: "onboarding.imm.plans.machines.five",
    machinesFallback: "Up to 5 active machines",
    popular: true,
  },
  {
    id: "next_max",
    shortName: "Max",
    price: "$200",
    taglineKey: "onboarding.imm.plans.max.tagline",
    taglineFallback: "Heavy monorepos and up to 5 machines at once.",
    compute: "32 vCPU, 64 GB RAM",
    disk: "256 GB disk per VM",
    machinesKey: "onboarding.imm.plans.machines.five",
    machinesFallback: "Up to 5 active machines",
    popular: false,
  },
] as const;

type OnboardingPlanId = (typeof ONBOARDING_PLANS)[number]["id"];

function PricingWallStage({ state, send, strings }: { state: ImmersivePayload; send: SendFn; strings: Strings }) {
  const [featuredPlan, setFeaturedPlan] = useState<OnboardingPlanId>("next_pro");
  const gridRef = useRef<HTMLDivElement>(null);

  const perMonthLabel = tr(strings, "onboarding.imm.plans.perMonth", "/mo");
  const popularLabel = tr(strings, "onboarding.imm.plans.popular", "Popular");
  const includedModelsLabel = tr(strings, "onboarding.imm.plans.includedModels", "Included models & sync");

  const handleGridKeyDown = (event: React.KeyboardEvent<HTMLElement>, index: number) => {
    if (event.altKey || event.ctrlKey || event.metaKey || event.shiftKey) return;
    const step =
      event.key === "ArrowLeft" || event.key === "ArrowUp"
        ? -1
        : event.key === "ArrowRight" || event.key === "ArrowDown"
          ? 1
          : 0;
    if (!step) return;
    event.preventDefault();
    const nextIdx = (index + step + ONBOARDING_PLANS.length) % ONBOARDING_PLANS.length;
    const nextPlan = ONBOARDING_PLANS[nextIdx];
    setFeaturedPlan(nextPlan.id);
    const buttons = gridRef.current?.querySelectorAll<HTMLButtonElement>('[data-action="subscribe"]');
    const target = buttons?.[nextIdx];
    if (target) focusRoute(target, "person", "pricing tier arrow key navigation");
  };

  return (
    <div className="imm-card-stage">
      <div className="imm-glass-card imm-plans-card">
        <div className="imm-card-header">
          <img className="imm-card-icon" src={CMUX_DARK_ICON_DATA_URI} alt="cmux" />
          <h1 className="imm-card-title">{tr(strings, "onboarding.imm.plans.title", "Choose Your Plan")}</h1>
          <p className="imm-card-sub imm-plans-sub">
            {tr(
              strings,
              "onboarding.imm.plans.subCloud",
              "Use local agents free on your Mac, or upgrade for dedicated Cloud machines that keep running while your Mac sleeps.",
            )}
          </p>
        </div>

        <div ref={gridRef} className="imm-plans-grid">
          {ONBOARDING_PLANS.map((plan, index) => {
            const isFeatured = plan.id === featuredPlan;
            const ctaLabel = tr(
              strings,
              `onboarding.imm.plans.get.${plan.shortName.toLowerCase()}`,
              `Get ${plan.shortName}`,
            );
            return (
              <article
                key={plan.id}
                className="imm-plan-tier"
                data-plan={plan.id}
                data-featured={isFeatured ? "true" : undefined}
                onPointerEnter={() => setFeaturedPlan(plan.id)}
              >
                <div className="imm-plan-tier-head">
                  <span className="imm-plan-tier-name">{plan.shortName}</span>
                  {plan.popular && <span className="imm-plan-tier-badge">{popularLabel}</span>}
                </div>

                <div className="imm-plan-tier-price">
                  <strong>{plan.price}</strong>
                  <span>{perMonthLabel}</span>
                </div>

                <p className="imm-plan-tier-tagline">{tr(strings, plan.taglineKey, plan.taglineFallback)}</p>

                <ul className="imm-plan-tier-specs">
                  <li>
                    <svg width="12" height="12" viewBox="0 0 12 12" fill="none" aria-hidden="true">
                      <path
                        d="M2.25 6.4L4.8 8.95L9.75 3.35"
                        stroke="currentColor"
                        strokeWidth="1.5"
                        strokeLinecap="round"
                        strokeLinejoin="round"
                      />
                    </svg>
                    <span>{plan.compute}</span>
                  </li>
                  <li>
                    <svg width="12" height="12" viewBox="0 0 12 12" fill="none" aria-hidden="true">
                      <path
                        d="M2.25 6.4L4.8 8.95L9.75 3.35"
                        stroke="currentColor"
                        strokeWidth="1.5"
                        strokeLinecap="round"
                        strokeLinejoin="round"
                      />
                    </svg>
                    <span>{plan.disk}</span>
                  </li>
                  <li>
                    <svg width="12" height="12" viewBox="0 0 12 12" fill="none" aria-hidden="true">
                      <path
                        d="M2.25 6.4L4.8 8.95L9.75 3.35"
                        stroke="currentColor"
                        strokeWidth="1.5"
                        strokeLinecap="round"
                        strokeLinejoin="round"
                      />
                    </svg>
                    <span>{tr(strings, plan.machinesKey, plan.machinesFallback)}</span>
                  </li>
                  <li>
                    <svg width="12" height="12" viewBox="0 0 12 12" fill="none" aria-hidden="true">
                      <path
                        d="M2.25 6.4L4.8 8.95L9.75 3.35"
                        stroke="currentColor"
                        strokeWidth="1.5"
                        strokeLinecap="round"
                        strokeLinejoin="round"
                      />
                    </svg>
                    <span>{includedModelsLabel}</span>
                  </li>
                </ul>

                <div className="imm-plan-tier-cta">
                  <Button
                    bare
                    type="button"
                    className="imm-plan-cta-btn"
                    data-action="subscribe"
                    data-plan={plan.id}
                    data-featured={isFeatured ? "true" : "false"}
                    onFocus={() => setFeaturedPlan(plan.id)}
                    onKeyDown={(event) => handleGridKeyDown(event, index)}
                    onMouseEnter={() => send("playCue", { cue: "hover" })}
                    onClick={() => {
                      setFeaturedPlan(plan.id);
                      send("openBilling", { plan: plan.id });
                    }}
                  >
                    {ctaLabel}
                  </Button>
                </div>
              </article>
            );
          })}
        </div>

        <div className="imm-plans-perks">
          <div className="imm-plans-perk">
            <svg width="14" height="14" viewBox="0 0 16 16" fill="none" aria-hidden="true">
              <path
                d="M4.5 12.25H11.8C13.3 12.25 14.5 11.08 14.5 9.65C14.5 8.33 13.5 7.25 12.22 7.09C11.86 4.92 9.98 3.25 7.7 3.25C5.2 3.25 3.18 5.23 3.1 7.71C2.17 8.07 1.5 8.97 1.5 10.02C1.5 11.26 2.52 12.25 3.78 12.25H4.5Z"
                stroke="currentColor"
                strokeWidth="1.3"
                strokeLinejoin="round"
              />
            </svg>
            <div className="imm-plans-perk-copy">
              <div className="imm-plans-perk-title">
                {tr(strings, "onboarding.imm.plans.perk.cloudTitle", "Runs while you sleep")}
              </div>
              <div className="imm-plans-perk-detail">
                {tr(
                  strings,
                  "onboarding.imm.plans.perk.cloudDetail",
                  "Remote Linux VMs keep agents active when your Mac closes.",
                )}
              </div>
            </div>
          </div>

          <div className="imm-plans-perk">
            <svg width="14" height="14" viewBox="0 0 16 16" fill="none" aria-hidden="true">
              <path
                d="M8 2.25L9.55 6.45L13.75 8L9.55 9.55L8 13.75L6.45 9.55L2.25 8L6.45 6.45L8 2.25Z"
                stroke="currentColor"
                strokeWidth="1.3"
                strokeLinejoin="round"
              />
            </svg>
            <div className="imm-plans-perk-copy">
              <div className="imm-plans-perk-title">
                {tr(strings, "onboarding.imm.plans.perk.modelsTitle", "Included AI models")}
              </div>
              <div className="imm-plans-perk-detail">
                {tr(
                  strings,
                  "onboarding.imm.plans.perk.modelsDetail",
                  "Start coding right away with no separate API keys.",
                )}
              </div>
            </div>
          </div>

          <div className="imm-plans-perk">
            <svg width="14" height="14" viewBox="0 0 16 16" fill="none" aria-hidden="true">
              <rect x="2" y="3.25" width="8.5" height="6.25" rx="1.4" stroke="currentColor" strokeWidth="1.3" />
              <path d="M4.25 12H8.25" stroke="currentColor" strokeWidth="1.3" strokeLinecap="round" />
              <rect x="10.75" y="6.25" width="3.5" height="6.5" rx="1" stroke="currentColor" strokeWidth="1.3" />
            </svg>
            <div className="imm-plans-perk-copy">
              <div className="imm-plans-perk-title">
                {tr(strings, "onboarding.imm.plans.perk.syncTitle", "Mac & iPhone sync")}
              </div>
              <div className="imm-plans-perk-detail">
                {tr(
                  strings,
                  "onboarding.imm.plans.perk.syncDetail",
                  "Follow live sessions and steer agents away from your desk.",
                )}
              </div>
            </div>
          </div>
        </div>

        <div className="imm-plans-footer">
          {state.isSignedInToCmux ? (
            <span className="imm-plans-signed-in">✓ {tr(strings, "onboarding.agents.auth.signedIn", "Signed in")}</span>
          ) : (
            <Button
              bare
              type="button"
              className="imm-quiet-link imm-plans-signin-link"
              onClick={() => send("cmuxSignIn")}
            >
              {tr(strings, "onboarding.imm.plans.signInExisting", "Already subscribed? Sign in")}
            </Button>
          )}

          <Button
            bare
            type="button"
            className="imm-plans-free-btn"
            onMouseEnter={() => send("playCue", { cue: "hover" })}
            onClick={() => send("nextStage")}
          >
            <span>{tr(strings, "onboarding.imm.plans.continueFree", "Continue with Free")}</span>
            <span className="imm-enter-cap" aria-hidden="true">
              ↵
            </span>
          </Button>
        </div>
      </div>

      <StepDots state={state} send={send} />
    </div>
  );
}

const PROMPT_LETTERS = ["c", "m", "u", "x"] as const;
const PROMPT_CARET_GAP = 7;

function WelcomeCardStage({
  state,
  send,
  strings,
  onLaunchingChange,
}: {
  state: ImmersivePayload;
  send: SendFn;
  strings: Strings;
  onLaunchingChange?: (launching: boolean) => void;
}) {
  const [typedCount, setTypedCount] = useState(0);
  const [caretPhase, setCaretPhase] = useState<"hidden" | "typing" | "idle">("hidden");
  const [caretX, setCaretX] = useState(0);
  const [captionRevealed, setCaptionRevealed] = useState(false);
  const [launching, setLaunching] = useState(false);
  const [lockupShiftX, setLockupShiftX] = useState<number | null>(null);
  const [glideReady, setGlideReady] = useState(false);

  const lockupRef = useRef<HTMLDivElement>(null);
  const chevRef = useRef<HTMLSpanElement>(null);
  const wordRef = useRef<HTMLSpanElement>(null);
  const caretRef = useRef<HTMLSpanElement>(null);
  const charRefs = useRef<Array<HTMLSpanElement | null>>([]);
  const timersRef = useRef<number[]>([]);
  const eatRafRef = useRef(0);
  const launchingRef = useRef(false);
  const sendRef = useRef(send);
  sendRef.current = send;
  const handleLaunchRef = useRef<() => void>(() => {});

  const measureCaretX = (count: number) => {
    if (count <= 0) return 0;
    const el = charRefs.current[count - 1];
    if (!el) return 0;
    return el.offsetLeft + el.offsetWidth + PROMPT_CARET_GAP;
  };

  useLayoutEffect(() => {
    launchingRef.current = false;
    setLaunching(false);
    onLaunchingChange?.(false);
    cancelAnimationFrame(eatRafRef.current);

    const reduced = window.matchMedia("(prefers-reduced-motion: reduce)").matches;
    const lockupEl = lockupRef.current;
    const chevEl = chevRef.current;
    const measuredShift =
      !reduced && lockupEl && chevEl
        ? Math.round((lockupEl.getBoundingClientRect().width - chevEl.getBoundingClientRect().width) * 0.5)
        : 0;
    const reducedCaretX = reduced ? measureCaretX(PROMPT_LETTERS.length) : 0;

    if (chevRef.current) {
      chevRef.current.style.transform = "";
      chevRef.current.style.transition = "";
      chevRef.current.style.animation = "";
      chevRef.current.style.opacity = "";
      chevRef.current.style.filter = "";
    }
    if (wordRef.current) {
      wordRef.current.style.clipPath = "";
      wordRef.current.style.opacity = "";
      wordRef.current.style.filter = "";
    }

    if (reduced) {
      setLockupShiftX(0);
      setGlideReady(false);
      setTypedCount(PROMPT_LETTERS.length);
      setCaretX(reducedCaretX);
      setCaretPhase("hidden");
      setCaptionRevealed(true);
      return;
    }

    setLockupShiftX(measuredShift);
    setGlideReady(false);
    setTypedCount(0);
    setCaretX(0);
    setCaretPhase("hidden");
    setCaptionRevealed(false);
  }, [state.splashReplayNonce]);

  const handleLaunch = () => {
    if (launchingRef.current) return;
    launchingRef.current = true;

    timersRef.current.forEach((id) => window.clearTimeout(id));
    cancelAnimationFrame(eatRafRef.current);

    const reduced = window.matchMedia("(prefers-reduced-motion: reduce)").matches;
    if (reduced) {
      sendRef.current("finish", { completed: true });
      return;
    }

    const endX = measureCaretX(PROMPT_LETTERS.length);
    setTypedCount(PROMPT_LETTERS.length);
    setCaretX(endX);
    setCaretPhase("hidden");
    setLockupShiftX(0);
    setLaunching(true);
    onLaunchingChange?.(true);

    const chevEl = chevRef.current;
    const wordEl = wordRef.current;
    const caretEl = caretRef.current;
    if (!chevEl || !wordEl) {
      sendRef.current("finish", { completed: true });
      return;
    }

    const gapPx = 15;
    const chevW = chevEl.getBoundingClientRect().width || 21.24;
    const totalEatDist = endX + gapPx + chevW + 8;
    const letterCenters = charRefs.current.map((el) => (el ? el.offsetLeft + el.offsetWidth * 0.45 : Infinity));

    chevEl.style.transition = "none";
    chevEl.style.animation = "none";
    wordEl.style.filter = "none";
    if (caretEl) caretEl.style.animation = "none";
    const eatenTicks = [false, false, false, false];

    const windupMs = 100;
    const eatMs = 460;
    const holdMs = MOTION_MS.quick;
    const startTime = performance.now();

    const easeInOutCubic = (t: number) => (t < 0.5 ? 4 * t * t * t : 1 - Math.pow(-2 * t + 2, 3) / 2);

    const step = (now: number) => {
      const elapsed = now - startTime;

      if (elapsed < windupMs) {
        const p = elapsed / windupMs;
        const pull = -7 * Math.sin(p * Math.PI * 0.5);
        chevEl.style.transform = `translate(${pull.toFixed(2)}px, 0px) scale(${(1 - 0.04 * p).toFixed(3)}, ${(1 + 0.05 * p).toFixed(3)})`;
        eatRafRef.current = requestAnimationFrame(step);
        return;
      }

      const eatElapsed = elapsed - windupMs;
      if (eatElapsed < eatMs) {
        const u = easeInOutCubic(eatElapsed / eatMs);
        const tx = -7 + u * (totalEatDist + 7);
        const chomp = Math.sin(u * Math.PI * 4) * 0.055;
        chevEl.style.transform = `translate(${tx.toFixed(2)}px, 0px) scale(${(1 + chomp).toFixed(3)}, ${(1 - chomp * 0.7).toFixed(3)})`;

        const tipX = tx - gapPx;
        const backX = tipX - chevW * 0.85;
        const cutBack = Math.max(-8, backX);
        const cutTip = Math.max(-8, tipX - 3);
        wordEl.style.clipPath = `polygon(${cutBack.toFixed(1)}px -20%, 140% -20%, 140% 130%, ${cutBack.toFixed(1)}px 130%, ${cutTip.toFixed(1)}px 57%)`;

        for (let i = 0; i < letterCenters.length; i += 1) {
          if (!eatenTicks[i] && tipX >= letterCenters[i]) {
            eatenTicks[i] = true;
            sendRef.current("playCue", { cue: "keystroke" });
          }
        }

        eatRafRef.current = requestAnimationFrame(step);
        return;
      }

      // Text fully eaten; brief crisp beat of lone `>` before launching into app
      wordEl.style.clipPath = "inset(0 0 0 140%)";
      wordEl.style.opacity = "0";
      chevEl.style.transform = `translate(${totalEatDist.toFixed(2)}px, 0px) scale(1, 1)`;

      if (eatElapsed < eatMs + holdMs) {
        eatRafRef.current = requestAnimationFrame(step);
        return;
      }

      sendRef.current("playCue", { cue: "keyReturn" });
      const eatFrames = [
        { transform: `translate(${totalEatDist.toFixed(1)}px, 0px) scale(1)`, opacity: 1, filter: "blur(0px)" },
        {
          transform: `translate(${(totalEatDist + 48).toFixed(1)}px, 0px) scale(1.16)`,
          opacity: 0,
          filter: "blur(8px)",
        },
      ];
      const eatOpts: KeyframeAnimationOptions = {
        duration: 220, // motion-allow: approved immersive onboarding choreography
        easing: "cubic-bezier(0.32, 0.72, 0, 1)",
        fill: "forwards",
      };
      chevEl.animate(eatFrames, eatOpts); // motion-allow: approved immersive onboarding choreography
      timersRef.current.push(
        window.setTimeout(() => {
          sendRef.current("finish", { completed: true });
        }, 160),
      );
    };

    eatRafRef.current = requestAnimationFrame(step);
  };
  handleLaunchRef.current = handleLaunch;

  useEffect(() => {
    const timers: number[] = [];
    timersRef.current = timers;
    const schedule = (fn: () => void, ms: number) => {
      timers.push(window.setTimeout(fn, ms));
    };

    const reduced = window.matchMedia("(prefers-reduced-motion: reduce)").matches;
    if (reduced) {
      schedule(() => {
        handleLaunchRef.current();
      }, 1400);
      return () => {
        timers.forEach((id) => window.clearTimeout(id));
      };
    }

    // Beat 2: smoothly glide lockup left and type c-m-u-x
    schedule(() => {
      setGlideReady(true);
      setLockupShiftX(0);
      setCaretPhase("typing");
    }, 300);

    const stepMs = MOTION_MS.quick;
    PROMPT_LETTERS.forEach((_, idx) => {
      schedule(
        () => {
          const nextCount = idx + 1;
          setTypedCount(nextCount);
          setCaretX(measureCaretX(nextCount));
          sendRef.current("playCue", { cue: "keystroke" });
        },
        360 + idx * stepMs,
      );
    });

    const typedDoneAt = 360 + PROMPT_LETTERS.length * stepMs;

    // Beat 3: hide cursor once "cmux" finishes typing and reveal "Welcome to cmux"
    schedule(() => {
      setCaretPhase("hidden");
      setCaptionRevealed(true);
    }, typedDoneAt + 80);

    // Beat 4: auto-play the chevron chomp outro and enter the app
    schedule(() => {
      handleLaunchRef.current();
    }, typedDoneAt + 1250);

    return () => {
      timers.forEach((id) => window.clearTimeout(id));
      cancelAnimationFrame(eatRafRef.current);
    };
  }, [state.splashReplayNonce]);

  useEffect(() => {
    const win = window as Window & { __cmuxFinaleLaunch?: () => void };
    const trigger = () => handleLaunchRef.current();
    win.__cmuxFinaleLaunch = trigger;
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === "Enter" && !e.metaKey && !e.ctrlKey && !e.altKey) {
        e.preventDefault();
        handleLaunchRef.current();
      }
    };
    window.addEventListener("keydown", onKeyDown);
    return () => {
      if (win.__cmuxFinaleLaunch === trigger) {
        delete win.__cmuxFinaleLaunch;
      }
      window.removeEventListener("keydown", onKeyDown);
    };
  }, []);

  const lockupStyle: CSSProperties = {
    transform: lockupShiftX !== null ? `translateX(${lockupShiftX}px)` : undefined,
    transition: glideReady && !launching ? "transform 340ms cubic-bezier(0.22, 1, 0.36, 1)" : "none", // motion-allow: approved immersive onboarding choreography
  };

  return (
    <div className="imm-finale" data-launching={launching}>
      <div className="imm-finale-hero">
        <div className="imm-prompt-stage">
          <div ref={lockupRef} className="imm-prompt-lockup" dir="ltr" style={lockupStyle} data-launching={launching}>
            <span ref={chevRef} className="imm-prompt-chev" aria-hidden="true">
              <svg width="21.24" height="29.5" viewBox="0 0 1440 2000" fill="none">
                <path d="M0 0 L1440 1000 L0 2000 L0 1576 L788 1000 L0 424 Z" fill="currentColor" />
              </svg>
            </span>
            <span ref={wordRef} className="imm-prompt-word" aria-label="cmux">
              {PROMPT_LETTERS.map((ch, i) => (
                <span
                  key={ch}
                  ref={(el) => {
                    charRefs.current[i] = el;
                  }}
                  className="imm-prompt-char"
                  data-typed={i < typedCount}
                >
                  {ch}
                </span>
              ))}
              <span
                ref={caretRef}
                className="imm-prompt-caret"
                data-phase={caretPhase}
                style={{ "--caret-x": `${caretX}px` } as CSSProperties}
                aria-hidden="true"
              />
            </span>
          </div>
        </div>

        <div className="imm-finale-copy" data-revealed={captionRevealed}>
          <h1 className="imm-finale-title">{tr(strings, "onboarding.imm.finale.title", "Welcome to cmux")}</h1>
          <p className="imm-finale-sub">
            {tr(strings, "onboarding.imm.finale.sub", "You're all set. Start your first agent session.")}
          </p>
        </div>
      </div>

      <div className="imm-bottom-cta imm-finale-footer" style={{ paddingBottom: 8 }}>
        <StepDots state={state} send={send} />
      </div>
    </div>
  );
}
