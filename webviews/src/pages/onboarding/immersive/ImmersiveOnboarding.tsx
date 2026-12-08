import { useEffect, useLayoutEffect, useRef, useState, type CSSProperties } from "react";
import type { PageClient } from "../../shared/pageClient";
import type { Strings } from "../../shared/i18n";
import { intl } from "../../../ui/intl";
import { ImmersiveStringsContext, useImmersiveStrings } from "./immersiveStrings";
import { DENSITY_BODY_POINTS, checkedStep, samplePoints, textSizeChoices } from "../../../ui/textSize";
import { CMUX_DARK_ICON_DATA_URI, SplashBezelBounceStage } from "./SplashBezelBounceStage";
import realWorkflowAgentsImg from "./assets/real-workflow-agents.png";
import realWorkflowTerminalImg from "./assets/real-workflow-terminal.png";
import { MOTION_MS } from "../../../motion/scale.generated";
import { BrowserImportView } from "../BrowserImportView";
import {
  IMPORT_KIND_LABEL_KEYS,
  formatImmersiveCounts,
  importKindLabel,
  isActualWebBrowserRow,
  useDarkTemplateIcons,
} from "../browserImportModel";
import "./immersive.css";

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
  agents: Array<{
    id: string;
    name: string;
    installed: boolean;
    signedIn: boolean;
    installState?: "installing" | "failed" | null;
    icon?: string | null;
  }>;
  launchAtLogin: boolean;
  accessibilityGranted: boolean;
  screenRecordingGranted: boolean;
  allPermissionsGranted: boolean;
  importer?: ImmersiveImporterPayload | null;
  importerCanStart?: boolean;
  importerFlowProgress?: number | null;
  classicImport?: ImmersiveClassicImportPayload | null;
  workStyle: "gui" | "terminal";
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
}

/** Each hand-off's card: where it opened (the title's key) and what to do there (the step's key). */
const HANDOFF_WAIT_STEPS: Record<string, { where: string; step: string }> = {
  accessibility: {
    where: "onboarding.immersive.handoff.title.systemSettings",
    step: "onboarding.immersive.handoff.step.accessibility",
  },
  screenRecording: {
    where: "onboarding.immersive.handoff.title.systemSettings",
    step: "onboarding.immersive.handoff.step.screenRecording",
  },
  fullDiskAccess: {
    where: "onboarding.immersive.handoff.title.systemSettings",
    step: "onboarding.immersive.handoff.step.fullDiskAccess",
  },
  folderAccess: {
    where: "onboarding.immersive.handoff.title.folderWindow",
    step: "onboarding.immersive.handoff.step.folderAccess",
  },
  importFiles: {
    where: "onboarding.immersive.handoff.title.fileWindow",
    step: "onboarding.immersive.handoff.step.importFiles",
  },
  passwordCSV: {
    where: "onboarding.immersive.handoff.title.browser",
    step: "onboarding.immersive.handoff.step.passwordCSV",
  },
  passwordAuthorization: {
    where: "onboarding.immersive.handoff.title.passwordPrompt",
    step: "onboarding.immersive.handoff.step.passwordAuthorization",
  },
  agentSignIn: {
    where: "onboarding.immersive.handoff.title.signInWindow",
    step: "onboarding.immersive.handoff.step.agentSignIn",
  },
  externalLink: {
    where: "onboarding.immersive.handoff.title.otherApp",
    step: "onboarding.immersive.handoff.step.externalLink",
  },
};

/** The card's line while the person is in another app, panel or prompt: what to do, where it opened, the way back. */
function HandoffWaitNote({ state, send }: { state: ImmersivePayload; send: SendFn }) {
  const s = useImmersiveStrings();
  const wait = state.handoffWait;
  if (!wait) return null;
  const copy = HANDOFF_WAIT_STEPS[wait.reason] ?? HANDOFF_WAIT_STEPS.externalLink!;
  const where =
    wait.placement === "otherDisplay"
      ? s.t("onboarding.immersive.handoff.otherDisplay")
      : wait.placement === "followed"
        ? s.t("onboarding.immersive.handoff.followed")
        : "";
  return (
    <div className="imm-settings-wait" role="status" aria-live="polite" data-placement={wait.placement}>
      <div className="imm-settings-wait-title">{s.t(copy.where)}</div>
      <div className="imm-settings-wait-detail">
        {s.t(copy.step)}
        {where && ` ${where}`}
      </div>
      <button type="button" className="imm-quiet-link" onClick={() => send("handoffReturn")}>
        {s.t("onboarding.immersive.handoff.done")}
      </button>
    </div>
  );
}

// l10n-exempt: English stage ids for the Dev bar; the step dots draw STAGE_LABEL_KEYS instead.
const DEFAULT_ACTIVE_STAGES: ReadonlyArray<{ stageIndex: number; label: string }> = [
  { stageIndex: 0, label: "Splash" },
  { stageIndex: 1, label: "Live Tour" },
  { stageIndex: 2, label: "Agents" },
  { stageIndex: 3, label: "Permissions" },
  { stageIndex: 4, label: "Import" },
  { stageIndex: 5, label: "Make Yours" },
  { stageIndex: 6, label: "Card" },
];

/** Each stage's name in the step dots, by stage index (the host's `activeStages` labels are English). */
const STAGE_LABEL_KEYS: Record<number, string> = {
  0: "onboarding.immersive.stage.splash",
  1: "onboarding.immersive.stage.tour",
  2: "onboarding.agents.title",
  3: "onboarding.immersive.stage.permissions",
  4: "onboarding.immersive.stage.import",
  5: "onboarding.immersive.stage.makeYours",
  6: "onboarding.immersive.stage.card",
  7: "onboarding.immersive.stage.iphone",
  8: "onboarding.immersive.stage.plans",
  9: "onboarding.immersive.stage.cloud",
};

// l10n-exempt: English stage ids for the Dev bar; the step dots draw STAGE_LABEL_KEYS instead.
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
  if (state.featureFlags.pricingWall) stages.push({ stageIndex: 8, label: "Plans" });
  if (state.featureFlags.cloud) stages.push({ stageIndex: 9, label: "Cloud" });
  stages.push({ stageIndex: 6, label: "Card" });
  return stages;
}

const PRACTICE_SHORTCUTS = [
  { id: "splitRight", keys: "⌘ D", label: "onboarding.immersive.shortcut.splitRight" },
  { id: "openBrowser", keys: "⇧ ⌘ L", label: "onboarding.immersive.shortcut.openBrowser" },
  { id: "splitDown", keys: "⇧ ⌘ D", label: "onboarding.immersive.shortcut.splitDown" },
  { id: "newSurface", keys: "⌃ `", label: "onboarding.immersive.shortcut.openTerminal" },
] as const;

/** The immersive onboarding, in the language of `strings` (main.tsx redraws it on a language change). */
export function ImmersiveOnboardingRoot({
  client,
  initial,
  strings,
}: {
  client: PageClient;
  initial: ImmersivePayload;
  strings: Strings;
}) {
  return (
    <ImmersiveStringsContext.Provider value={strings}>
      <ImmersiveOnboardingBody client={client} initial={initial} />
    </ImmersiveStringsContext.Provider>
  );
}

function ImmersiveOnboardingBody({ client, initial }: { client: PageClient; initial: ImmersivePayload }) {
  const [state, setState] = useState<ImmersivePayload>(initial);
  const [finaleLaunching, setFinaleLaunching] = useState(false);
  const [scrubHidesTopChrome, setScrubHidesTopChrome] = useState(false);
  const [ctaHop, setCtaHop] = useState(false);
  const ctaHopTimerRef = useRef<number | null>(null);
  const lastCtaHopAtRef = useRef(0);
  // Pre-decode installed browser icons & dark-template probe while Permissions is on screen so
  // Stage 5 (Import) lands with zero icon pop-in or vertical layout shift.
  useDarkTemplateIcons(state.importer?.rows ?? []);

  useEffect(() => {
    if (state.stageIndex !== 6) setFinaleLaunching(false);
    if (state.stageIndex !== 0) setScrubHidesTopChrome(false);
  }, [state.stageIndex]);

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

  const send = (action: string, extra: Record<string, unknown> = {}) => {
    void client.call("cmux.onboarding.immersive", { action, ...extra }).catch(() => {});
  };

  const completedShortcuts = new Set(state.completedShortcuts ?? []);

  if (state.surface === "tourTop") {
    return <TourTopHUD state={state} send={send} />;
  }
  if (state.surface === "tourBottom") {
    return (
      <TourBottomHUD
        state={state}
        send={send}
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
      onPointerDown={(e) => {
        if (state.isExpandingFromSplash || finaleLaunching || scrubHidesTopChrome) return;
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
        <LeftChrome state={state} send={send} />
        <RightChrome state={state} send={send} />
      </div>

      {state.stageIndex === 0 && (
        <SplashBezelBounceStage
          state={state}
          send={send}
          dots={<StepDots state={state} send={send} />}
          onScrubTopChromeHiddenChange={setScrubHidesTopChrome}
        />
      )}
      {state.stageIndex === 2 && <AgentsStage state={state} send={send} />}
      {state.stageIndex === 3 && <PermissionsStage state={state} send={send} />}
      {state.stageIndex === 7 && <MobileQRStage state={state} send={send} />}
      {state.stageIndex === 4 && <ImportStage state={state} send={send} />}
      {state.stageIndex === 5 && <PersonalizeStage state={state} send={send} />}
      {state.stageIndex === 8 && <PricingWallStage state={state} send={send} />}
      {state.stageIndex === 9 && <CloudStage state={state} send={send} />}
      {state.stageIndex === 6 && <WelcomeCardStage state={state} send={send} onLaunchingChange={setFinaleLaunching} />}
    </div>
  );
}

type SendFn = (action: string, extra?: Record<string, unknown>) => void;

function LeftChrome({ state, send }: { state: ImmersivePayload; send: SendFn }) {
  const s = useImmersiveStrings();
  const canGoBack = state.stageIndex > 0;
  const classicImporting = state.classicImport?.phase === "importing";
  return (
    <div className="imm-left-controls">
      {canGoBack && (
        <button
          type="button"
          className="imm-skip-btn imm-back-btn"
          aria-label={s.t("onboarding.button.back")}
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
          <span>{s.t("onboarding.button.back")}</span>
        </button>
      )}
      <DevBarSlot state={state} send={send} />
    </div>
  );
}

function RightChrome({ state, send }: { state: ImmersivePayload; send: SendFn }) {
  const s = useImmersiveStrings();
  return (
    <div className="imm-right-controls">
      <button
        type="button"
        className="imm-icon-btn"
        data-muted={state.isMuted}
        aria-label={s.t(state.isMuted ? "onboarding.immersive.unmute" : "onboarding.immersive.mute")}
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
      </button>

      {state.stageIndex !== 6 && (
        <button
          type="button"
          className="imm-skip-btn"
          disabled={state.classicImport?.phase === "importing"}
          onClick={() => send("finish", { completed: false })}
        >
          {s.t("onboarding.button.skip")}
        </button>
      )}
    </div>
  );
}

// l10n-exempt: the Dev bar is a developer tool (its Dev button, or ⌘⌥D, opens it); its labels name
// internal stages and actions and stay English.
function DevBarSlot({ state, send }: { state: ImmersivePayload; send: SendFn }) {
  if (!state.showDevBar) {
    return (
      <button type="button" className="imm-skip-btn" onClick={() => send("toggleDevBar")}>
        Dev
      </button>
    );
  }
  const activeStages = resolveActiveStages(state);
  return (
    <div className="imm-dev-bar">
      <span className="imm-dev-label">DEV · HMR</span>
      {activeStages.map((step, idx) =>
        step.stageIndex === 1 ? (
          [1, 2, 3, 4].map((b, i) => (
            <button
              key={`beat-${b}`}
              type="button"
              className="imm-dev-chip"
              data-active={state.stageIndex === 1 && state.beat === b}
              onClick={() => send("setBeat", { beat: b })}
            >
              {`${idx + 1}${String.fromCharCode(97 + i)}`}
            </button>
          ))
        ) : (
          <button
            key={step.stageIndex}
            type="button"
            className="imm-dev-chip"
            data-active={state.stageIndex === step.stageIndex}
            onClick={() => send("goTo", { stageIndex: step.stageIndex })}
          >
            {`${idx + 1} ${step.label}`}
          </button>
        ),
      )}

      <span className="imm-dev-sep" />

      <button type="button" className="imm-dev-action" onClick={() => send("refreshFeatureFlags")}>
        Flags
      </button>
      <button type="button" className="imm-dev-action" onClick={() => send("replay")}>
        Replay
      </button>
      <button
        type="button"
        className="imm-dev-action"
        data-tone="warn"
        title="Clean up all demo workspaces and reset to Splash"
        onClick={() => send("resetDemo")}
      >
        Reset
      </button>
      {state.stageIndex === 3 && (
        <button type="button" className="imm-dev-action" onClick={() => send("simGrant")}>
          Sim Grant
        </button>
      )}
      {state.stageIndex === 1 && (
        <button
          type="button"
          className="imm-dev-chip"
          data-active={state.tourAutoAdvance}
          onClick={() => send("toggleAuto")}
        >
          {state.tourAutoAdvance ? "Auto On" : "Auto Off"}
        </button>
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

      <button
        type="button"
        className="imm-dev-close"
        title="Hide Dev bar (Cmd+Opt+D)"
        onClick={() => send("toggleDevBar")}
      >
        ×
      </button>
    </div>
  );
}

function StepDots({ state, send }: { state: ImmersivePayload; send: SendFn }) {
  const s = useImmersiveStrings();
  const classicImporting = state.classicImport?.phase === "importing";
  const stages = resolveActiveStages(state);
  return (
    <div className="imm-dots" role="navigation" aria-label={s.t("onboarding.immersive.steps")}>
      {stages.map((step, idx) => (
        <button
          key={step.stageIndex}
          type="button"
          className="imm-dot-btn"
          data-active={state.stageIndex === step.stageIndex}
          aria-label={s.format(
            "onboarding.immersive.step",
            String(idx + 1),
            STAGE_LABEL_KEYS[step.stageIndex] ? s.t(STAGE_LABEL_KEYS[step.stageIndex]!) : step.label,
          )}
          aria-current={state.stageIndex === step.stageIndex ? "step" : undefined}
          disabled={classicImporting}
          onClick={() => send("goTo", { stageIndex: step.stageIndex })}
        >
          <span className="imm-dot" />
        </button>
      ))}
    </div>
  );
}

/* =========================================================================
 * Stage 2: Tour Top & Bottom HUDs (Gated Interactive Steps + Tactile Nudge)
 * ========================================================================= */

/** Each tour beat's title and subtitle, by beat number (TourBeat in ImmersiveOnboardingState.swift). */
const TOUR_BEAT_KEYS: Record<number, { title: string; subtitle: string }> = {
  1: { title: "onboarding.immersive.tour.chat.title", subtitle: "onboarding.immersive.tour.chat.subtitle" },
  2: { title: "onboarding.immersive.tour.shortcuts.title", subtitle: "onboarding.immersive.tour.shortcuts.subtitle" },
  3: { title: "onboarding.immersive.tour.browser.title", subtitle: "onboarding.immersive.tour.browser.subtitle" },
  4: { title: "onboarding.immersive.tour.jumpBack.title", subtitle: "onboarding.immersive.tour.jumpBack.subtitle" },
};

function TourTopHUD({ state, send }: { state: ImmersivePayload; send: SendFn }) {
  const s = useImmersiveStrings();
  // The host sends each beat's copy in English (TourBeat.title, .subtitle); the page draws its own translation.
  const beatKeys = TOUR_BEAT_KEYS[state.beat];
  const title = beatKeys ? s.t(beatKeys.title) : state.tourTitle;
  const subtitle = beatKeys ? s.t(beatKeys.subtitle) : state.tourSubtitle;
  const [prevCopy, setPrevCopy] = useState<{
    key: number;
    counter: string;
    title: string;
    subtitle: string;
  } | null>(null);
  const lastBeatRef = useRef({
    beat: state.beat,
    counter: state.tourCounter,
    title: title,
    subtitle: subtitle,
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
        title: title,
        subtitle: subtitle,
      };
      const t = window.setTimeout(() => setPrevCopy(null), 320);
      return () => window.clearTimeout(t);
    }
    lastBeatRef.current = {
      beat: state.beat,
      counter: state.tourCounter,
      title: title,
      subtitle: subtitle,
    };
  }, [state.beat, state.tourCounter, title, subtitle]);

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
        <LeftChrome state={state} send={send} />
        <RightChrome state={state} send={send} />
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
          {title}
        </h1>
      </div>

      <div className="imm-glass-slot imm-tour-sub-slot">
        {prevCopy && (
          <p key={`out-${prevCopy.key}`} className="imm-tour-sub imm-glass-out" aria-hidden="true">
            {prevCopy.subtitle}
          </p>
        )}
        <p key={`in-${state.beat}`} className="imm-tour-sub imm-glass-in imm-glass-sub">
          {subtitle}
        </p>
      </div>
    </div>
  );
}

function TourBottomHUD({
  state,
  send,
  completedShortcuts,
  onTriggerShortcut,
}: {
  state: ImmersivePayload;
  send: SendFn;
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

  const s = useImmersiveStrings();
  const primaryLabel = isNudged
    ? state.nudgeMessage
    : s.t(isFinalBeat ? "onboarding.immersive.next" : "onboarding.button.continue");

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
                  <button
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
                    <span className="imm-kbd">{sc.keys}</span>
                    <span>{s.t(sc.label)}</span>
                  </button>
                );
              })}
            </div>
          )}

          <button
            type="button"
            className={showNextStyle ? "imm-primary-pill imm-tour-next" : "imm-continue-pill"}
            data-gated={isGated}
            data-nudged={isNudged}
            data-shake={shaking}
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
          </button>

          {isGated && (
            <button type="button" className="imm-quiet-skip" onClick={() => send("advance", { force: true })}>
              {s.t("onboarding.immersive.skipStep")}
            </button>
          )}
        </div>
      )}

      <StepDots state={state} send={send} />
    </div>
  );
}

const HIDDEN_AGENT_IDS = new Set(["chief", "codex-acp", "codex-app-server", "opencode-v2"]);

const AGENT_DISPLAY_NAMES: Record<string, string> = {
  claude: "Claude Code",
  codex: "Codex",
  "github-copilot": "GitHub Copilot",
  opencode: "OpenCode",
  antigravity: "Antigravity",
  gemini: "Gemini CLI",
  amp: "Amp",
};

const AGENT_PRIORITY: Record<string, number> = {
  claude: 0,
  codex: 1,
  "github-copilot": 2,
  opencode: 3,
  antigravity: 4,
};

function curateAgents(agents: ImmersivePayload["agents"]): ImmersivePayload["agents"] {
  const seen = new Set<string>();
  const filtered = agents.filter((agent) => {
    const id = agent.id.toLowerCase();
    if (HIDDEN_AGENT_IDS.has(id)) return false;
    if (id.endsWith("-acp") || id.endsWith("-app-server") || id.endsWith("-v2")) return false;
    if (seen.has(id)) return false;
    seen.add(id);
    return true;
  });

  return filtered
    .map((agent) => ({
      ...agent,
      name: AGENT_DISPLAY_NAMES[agent.id.toLowerCase()] ?? agent.name,
    }))
    .sort((a, b) => {
      // 1. Ready / Connected first
      const aReady = a.installed && a.signedIn ? 0 : a.installed ? 1 : 2;
      const bReady = b.installed && b.signedIn ? 0 : b.installed ? 1 : 2;
      if (aReady !== bReady) return aReady - bReady;
      // 2. Priority agents (Claude Code, Codex, ...)
      const aPrio = AGENT_PRIORITY[a.id.toLowerCase()] ?? 50;
      const bPrio = AGENT_PRIORITY[b.id.toLowerCase()] ?? 50;
      if (aPrio !== bPrio) return aPrio - bPrio;
      return a.name.localeCompare(b.name);
    });
}

function AgentsStage({ state, send }: { state: ImmersivePayload; send: SendFn }) {
  const s = useImmersiveStrings();
  const visibleAgents = curateAgents(state.agents);
  return (
    <div className="imm-card-stage">
      <div className="imm-glass-card">
        <div className="imm-card-header">
          <img className="imm-card-icon" src={CMUX_DARK_ICON_DATA_URI} alt="cmux" />
          <h1 className="imm-card-title">{s.t("onboarding.immersive.agents.title")}</h1>
          <p className="imm-card-sub">{s.t("onboarding.immersive.agents.detected")}</p>
        </div>

        <div className="imm-row-list">
          {!state.agentsLoaded && visibleAgents.length === 0 ? (
            <div className="imm-row" style={{ justifyContent: "center", padding: "24px 14px" }}>
              <span className="imm-row-detail">{s.t("onboarding.immersive.agents.checking")}</span>
            </div>
          ) : visibleAgents.length === 0 ? (
            <div className="imm-row" style={{ flexDirection: "column", padding: "20px 14px", textAlign: "center" }}>
              <span className="imm-row-title">{s.t("onboarding.immersive.agents.none")}</span>
              <span className="imm-row-detail">{s.t("onboarding.immersive.agents.none.detail")}</span>
            </div>
          ) : (
            visibleAgents.map((agent) => (
              <div key={agent.id} className="imm-row">
                <div className="imm-row-left">
                  {agent.icon ? (
                    <img className="imm-agent-icon" src={agent.icon} alt="" />
                  ) : (
                    <span
                      className="imm-agent-icon"
                      style={{
                        background:
                          "rgba(255,255,255,0.12)" /* colour-allow: approved immersive onboarding studio palette */,
                      }}
                    />
                  )}
                  <div>
                    <div className="imm-row-title">{agent.name}</div>
                    <div className="imm-row-detail" data-ok={agent.signedIn}>
                      {s.t(
                        agent.installState === "installing"
                          ? "onboarding.agents.installing"
                          : agent.installState === "failed"
                            ? "onboarding.immersive.agents.installFailed"
                            : !agent.installed
                              ? "onboarding.immersive.agents.available"
                              : agent.signedIn
                                ? "onboarding.immersive.agents.connected"
                                : "onboarding.immersive.agents.installed",
                      )}
                    </div>
                  </div>
                </div>

                {agent.installState === "installing" ? (
                  <span className="imm-row-detail">{s.t("onboarding.agents.installing")}</span>
                ) : !agent.installed ? (
                  <button
                    type="button"
                    className="imm-subtle-capsule"
                    onClick={() => send("agentInstall", { id: agent.id })}
                  >
                    {s.t("onboarding.agents.install")}
                  </button>
                ) : agent.signedIn ? (
                  <span className="imm-status-ok">✓ {s.t("onboarding.immersive.ready")}</span>
                ) : (
                  <button
                    type="button"
                    className="imm-subtle-capsule"
                    onClick={() => send("agentSignIn", { id: agent.id })}
                  >
                    {s.t("onboarding.agents.signIn")}
                  </button>
                )}
              </div>
            ))
          )}
        </div>

        <div className="imm-row">
          <div>
            <div className="imm-row-title">{s.t("onboarding.immersive.launchAtLogin")}</div>
            <div className="imm-row-detail">{s.t("onboarding.immersive.launchAtLogin.detail")}</div>
          </div>
          <button
            type="button"
            role="switch"
            aria-checked={state.launchAtLogin}
            className="imm-switch"
            data-on={state.launchAtLogin}
            onClick={() => send("toggleLaunchAtLogin")}
          >
            <span className="imm-switch-thumb" />
          </button>
        </div>

        <HandoffWaitNote state={state} send={send} />

        <button
          type="button"
          className="imm-primary-full"
          onMouseEnter={() => send("playCue", { cue: "hover" })}
          onClick={() => send("nextStage")}
        >
          <span>{s.t("onboarding.immersive.next")}</span>
          <span className="imm-enter-cap" aria-hidden="true">
            ↵
          </span>
        </button>
      </div>

      <StepDots state={state} send={send} />
    </div>
  );
}

function PermissionsStage({ state, send }: { state: ImmersivePayload; send: SendFn }) {
  const s = useImmersiveStrings();
  return (
    <div className="imm-card-stage">
      <div className="imm-glass-card imm-perms-card">
        <div className="imm-card-header">
          {(state.computerUseIcon || state.appIcon) && (
            <img className="imm-card-icon imm-perms-icon" src={state.computerUseIcon || state.appIcon || ""} alt="" />
          )}
          <h1 className="imm-card-title">{s.t("onboarding.immersive.permissions.title")}</h1>
          <p className="imm-card-sub">{s.t("onboarding.immersive.permissions.detail")}</p>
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
              <div className="imm-perm-title">{s.t("onboarding.computerUse.accessibility")}</div>
              <div className="imm-perm-detail">{s.t("onboarding.computerUse.accessibility.line")}</div>
            </div>
            {state.accessibilityGranted ? (
              <span className="imm-perm-done">
                {s.t("onboarding.computerUse.done")}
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
              <button
                type="button"
                className="imm-perm-allow"
                onMouseEnter={() => send("playCue", { cue: "hover" })}
                onClick={() => send("allowPermission", { pane: "accessibility" })}
              >
                {s.t("onboarding.computerUse.allow")}
              </button>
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
              <div className="imm-perm-title">{s.t("onboarding.computerUse.screenshots")}</div>
              <div className="imm-perm-detail">{s.t("onboarding.computerUse.screenshots.line")}</div>
            </div>
            {state.screenRecordingGranted ? (
              <span className="imm-perm-done">
                {s.t("onboarding.computerUse.done")}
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
              <button
                type="button"
                className="imm-perm-allow"
                onMouseEnter={() => send("playCue", { cue: "hover" })}
                onClick={() => send("allowPermission", { pane: "screenRecording" })}
              >
                {s.t("onboarding.computerUse.allow")}
              </button>
            )}
          </div>
        </div>

        <HandoffWaitNote state={state} send={send} />

        <div className="imm-perms-actions">
          {state.allPermissionsGranted ? (
            <button
              type="button"
              className="imm-primary-full"
              onMouseEnter={() => send("playCue", { cue: "hover" })}
              onClick={() => send("nextStage")}
            >
              <span>{s.t("onboarding.button.continue")}</span>
              <span className="imm-enter-cap" aria-hidden="true">
                ↵
              </span>
            </button>
          ) : (
            <>
              <button
                type="button"
                className="imm-primary-full"
                onMouseEnter={() => send("playCue", { cue: "hover" })}
                onClick={() => send("allowNextPermission")}
              >
                {s.t("onboarding.immersive.openSystemSettings")}
              </button>
              <button type="button" className="imm-quiet-link" onClick={() => send("nextStage")}>
                {s.t("onboarding.computerUse.notNow")}
              </button>
            </>
          )}
        </div>
      </div>

      <StepDots state={state} send={send} />
    </div>
  );
}

function MobileQRStage({ state, send }: { state: ImmersivePayload; send: SendFn }) {
  const s = useImmersiveStrings();
  const qrUrl = state.mobileQRURL || "https://cmux.com/ios";
  return (
    <div className="imm-card-stage">
      <div className="imm-glass-card">
        <div className="imm-card-header">
          <img className="imm-card-icon" src={CMUX_DARK_ICON_DATA_URI} alt="cmux" />
          <h1 className="imm-card-title">{s.t("onboarding.immersive.iphone.title")}</h1>
          <p className="imm-card-sub">{s.t("onboarding.immersive.iphone.detail")}</p>
        </div>

        <div className="imm-row imm-qr-box">
          {state.mobileQRDataURI && (
            <img
              className="imm-qr-img"
              src={state.mobileQRDataURI}
              alt={s.format("onboarding.immersive.iphone.qr", qrUrl)}
            />
          )}
          <span className="imm-row-detail">{qrUrl.replace(/^https?:\/\//, "")}</span>
        </div>

        <div className="imm-perms-actions">
          <button
            type="button"
            className="imm-primary-full"
            onMouseEnter={() => send("playCue", { cue: "hover" })}
            onClick={() => send("nextStage")}
          >
            <span>{s.t("onboarding.button.continue")}</span>
            <span className="imm-enter-cap" aria-hidden="true">
              ↵
            </span>
          </button>
          <button type="button" className="imm-quiet-link" onClick={() => send("nextStage")}>
            {s.t("onboarding.immersive.notNow")}
          </button>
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

function ClassicImportCard({ classic, send }: { classic: ImmersiveClassicImportPayload; send: SendFn }) {
  const s = useImmersiveStrings();
  const { phase, progress, workspaces, settingsOnly, message } = classic;
  const pct = Math.max(0, Math.min(100, Math.round(progress * 100)));
  const doneDetail = settingsOnly
    ? s.t("onboarding.immersive.classic.settingsImported")
    : workspaces === 0
      ? message || s.t("onboarding.immersive.classic.complete")
      : s.format("onboarding.immersive.classic.imported", String(workspaces));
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
              <div className="imm-row-detail">{s.t("onboarding.immersive.classic.detail")}</div>
            )}
            {phase === "importing" && (
              <div className="imm-row-detail">{s.t("onboarding.immersive.classic.importing")}</div>
            )}
            {phase === "done" && (
              <div className="imm-row-detail" data-ok="true">
                {doneDetail}
              </div>
            )}
            {phase === "alreadyImported" && (
              <div className="imm-row-detail" data-ok="true">
                {s.t("onboarding.immersive.classic.already")}
              </div>
            )}
            {phase === "classicRunning" && (
              <div className="imm-row-detail imm-classic-warn">
                {message || s.t("onboarding.immersive.classic.running")}
              </div>
            )}
            {phase === "failed" && (
              <div className="imm-row-detail imm-classic-err">
                {message || s.t("onboarding.immersive.classic.failed")}
              </div>
            )}
          </div>
        </div>

        {phase === "available" ? (
          <button
            type="button"
            className="imm-subtle-capsule imm-classic-import-btn"
            onClick={() => send("importClassic")}
          >
            {s.t("onboarding.button.import")}
          </button>
        ) : phase === "importing" ? (
          <span className="imm-row-detail">
            {pct > 0
              ? intl.NumberFormat(s.language, { style: "percent" }).format(pct / 100)
              : s.t("onboarding.immersive.importing")}
          </span>
        ) : phase === "done" ? (
          <span className="imm-status-ok">✓ {s.t("onboarding.button.done")}</span>
        ) : phase === "alreadyImported" ? (
          <span className="imm-status-ok">✓ {s.t("onboarding.immersive.imported")}</span>
        ) : (
          // retry-prompt-ok: importing cmux Classic opens saved pages, connects SSH hosts, and resumes chats only on explicit person click
          <button type="button" className="imm-subtle-capsule" onClick={() => send("importClassic")}>
            {s.t("onboarding.button.import")}
          </button>
        )}
      </div>

      {phase === "available" && (
        <div className="imm-classic-consent">{s.t("onboarding.immersive.classic.consent")}</div>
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

function ImportStage({ state, send }: { state: ImmersivePayload; send: SendFn }) {
  const s = useImmersiveStrings();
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
  const summaryText = isFinished ? formatImmersiveCounts(s, imp?.summary?.counts) : "";

  const actions = (
    <>
      <HandoffWaitNote state={state} send={send} />
      <div className="imm-perms-actions">
        {access ? (
          <>
            <button
              type="button"
              className="imm-primary-full"
              disabled={access.requesting}
              onMouseEnter={() => send("playCue", { cue: "hover" })}
              onClick={() => send("importStart")}
            >
              <span>
                {s.t(access.requesting ? "onboarding.immersive.access.waiting" : "onboarding.button.continue")}
              </span>
              {!access.requesting && (
                <span className="imm-enter-cap" aria-hidden="true">
                  ↵
                </span>
              )}
            </button>
            <button
              type="button"
              className="imm-quiet-link"
              disabled={access.requesting}
              onClick={() => send("importBackFromExplainer")}
            >
              {s.t("onboarding.immersive.import.backToBrowsers")}
            </button>
          </>
        ) : consent ? (
          <>
            <button
              type="button"
              className="imm-primary-full"
              disabled={consent.authorizing || !canStart}
              onMouseEnter={() => send("playCue", { cue: "hover" })}
              onClick={() => send("importStart")}
            >
              <span>
                {s.t(consent.authorizing ? "onboarding.immersive.authorizing" : "onboarding.button.beginImporting")}
              </span>
              {!consent.authorizing && (
                <span className="imm-enter-cap" aria-hidden="true">
                  ↵
                </span>
              )}
            </button>
            <button
              type="button"
              className="imm-quiet-link"
              disabled={consent.authorizing}
              onClick={() => send("importBackFromExplainer")}
            >
              {s.t("onboarding.immersive.import.backToBrowsers")}
            </button>
          </>
        ) : canStart && !isFinished ? (
          <>
            <button
              type="button"
              className="imm-primary-full"
              disabled={isDetecting || isImporting || classicImporting}
              onMouseEnter={() => send("playCue", { cue: "hover" })}
              onClick={() => send("importStart")}
            >
              <span>
                {s.t(
                  classicImporting
                    ? "onboarding.immersive.classic.importingButton"
                    : isImporting
                      ? "onboarding.immersive.importing"
                      : "onboarding.immersive.import.selected",
                )}
              </span>
              {!isImporting && !classicImporting && (
                <span className="imm-enter-cap" aria-hidden="true">
                  ↵
                </span>
              )}
            </button>
            <div className="imm-import-footer-links">
              <button
                type="button"
                className="imm-quiet-link"
                disabled={classicImporting}
                onClick={() => send("importFromFiles")}
              >
                {s.t("onboarding.immersive.import.fromFiles")}
              </button>
              <span className="imm-import-link-sep" aria-hidden="true">
                ·
              </span>
              <button
                type="button"
                className="imm-quiet-link"
                disabled={classicImporting}
                onClick={() => send("nextStage")}
              >
                {s.t(classic?.phase === "done" ? "onboarding.button.continue" : "onboarding.immersive.skipForNow")}
              </button>
            </div>
          </>
        ) : (
          <>
            <button
              type="button"
              className="imm-primary-full"
              disabled={isDetecting || classicImporting}
              onMouseEnter={() => send("playCue", { cue: "hover" })}
              onClick={() => send("nextStage")}
            >
              <span>
                {s.t(
                  classicImporting
                    ? "onboarding.immersive.classic.importingButton"
                    : isDetecting
                      ? "onboarding.immersive.import.checkingButton"
                      : "onboarding.button.continue",
                )}
              </span>
              {!isDetecting && !classicImporting && (
                <span className="imm-enter-cap" aria-hidden="true">
                  ↵
                </span>
              )}
            </button>
            {!isFinished && (
              <button
                type="button"
                className="imm-quiet-link"
                disabled={classicImporting}
                onClick={() => send("importFromFiles")}
              >
                {s.t("onboarding.immersive.import.fromFiles")}
              </button>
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
          beforeList={showClassic && classic ? <ClassicImportCard classic={classic} send={send} /> : undefined}
          hideEmptyList={showClassic && rows.length === 0 && !isDetecting}
          actions={actions}
          labels={{
            title: s.t(showClassic ? "onboarding.immersive.import.titleClassic" : "onboarding.immersive.import.title"),
            subtitle: s.t(
              showClassic ? "onboarding.immersive.import.detailClassic" : "onboarding.immersive.import.detail",
            ),
            notSearched: s.t("onboarding.immersive.import.checking"),
            checking: s.t("onboarding.immersive.import.checking"),
            emptyTitle: s.t("onboarding.immersive.import.none"),
            emptyDetail: s.t("onboarding.immersive.import.none.detail"),
            folderAccessNeeded: s.t("onboarding.immersive.import.folderNeeded"),
            allowAccess: s.t("onboarding.access.allow"),
            needsFullDiskAccess: s.t("onboarding.import.fda.subtitle"),
            openSystemSettings: s.t("onboarding.immersive.openSystemSettings"),
            defaultProfile: s.t("onboarding.immersive.import.defaultProfile"),
            done: s.t("onboarding.button.done"),
            importing: s.t("onboarding.immersive.importing"),
            waiting: s.t("onboarding.immersive.waiting"),
            failed: s.t("onboarding.immersive.failed"),
            keepInSyncTitle: s.t("onboarding.import.keepInSync"),
            keepInSyncDetail: s.t("onboarding.immersive.import.keepInSync.detail"),
            accessTitle: (browserName) => s.format("onboarding.access.title", browserName),
            accessHow: (browserName) => s.format("onboarding.immersive.access.explain", browserName),
            accessNotGranted: () => s.t("onboarding.immersive.access.notGranted"),
            consentTitle: s.t("onboarding.immersive.keychain.title"),
            consentLine: (keychainItems, includesFirefox) =>
              keychainItems.length > 0
                ? s.format(
                    includesFirefox
                      ? "onboarding.immersive.keychain.itemsFirefox"
                      : "onboarding.immersive.keychain.items",
                    intl.ListFormat(s.language, { type: "conjunction" }).format(keychainItems),
                  )
                : s.t(
                    includesFirefox
                      ? "onboarding.immersive.keychain.browserFirefox"
                      : "onboarding.immersive.keychain.browser",
                  ),
            consentDenied: s.t("onboarding.immersive.keychain.denied"),
            skipPasswords: s.t("onboarding.immersive.importWithoutPasswords"),
            passwordsCSV: s.t("onboarding.immersive.importPasswordsCSV"),
            kindLabel: (kind) => importKindLabel(s, kind),
            rowDetail: (row, needsFDA) => {
              const rowState = row.state?.kind ?? "idle";
              const importingKey = IMPORT_KIND_LABEL_KEYS[row.state?.dataKind ?? ""];
              const text =
                rowState === "done"
                  ? formatImmersiveCounts(s, row.state?.counts) || s.t("onboarding.immersive.imported")
                  : rowState === "importing"
                    ? importingKey
                      ? s.format("onboarding.immersive.import.importingKind", s.t(importingKey))
                      : s.t("onboarding.immersive.import.importingData")
                    : rowState === "waiting"
                      ? s.t("onboarding.immersive.waiting")
                      : rowState === "failed"
                        ? row.state?.reason || s.t("onboarding.immersive.import.couldNotImport")
                        : needsFDA
                          ? s.t("onboarding.import.fda.subtitle")
                          : row.profileName || s.t("onboarding.immersive.import.defaultProfile");
              return { text, tooltip: rowState === "failed" ? (row.state?.reason ?? null) : null };
            },
            summaryLine: () =>
              summaryText
                ? s.format("onboarding.immersive.import.summary", summaryText)
                : s.t("onboarding.immersive.import.complete"),
            targetLabel: s.t("onboarding.import.target.label"),
            targetNew: s.t("onboarding.import.target.new"),
            importFromBrowserAria: (browserName) => s.format("onboarding.immersive.import.from", browserName),
            dataGroupAria: s.t("onboarding.immersive.import.kinds"),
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

/** The core density presets' names (a preset the page does not know keeps the host's name). */
const DENSITY_NAME_KEYS: Record<string, string> = {
  compact: "onboarding.immersive.density.compact",
  cozy: "onboarding.immersive.density.cozy",
  default: "onboarding.immersive.density.standard",
  standard: "onboarding.immersive.density.standard",
  comfortable: "onboarding.immersive.density.comfortable",
};

function PersonalizeStage({ state, send }: { state: ImmersivePayload; send: SendFn }) {
  const s = useImmersiveStrings();
  const activeBackgroundName =
    state.backgrounds.find((bg) => (bg.id ?? null) === (state.background ?? null))?.name ??
    s.t("onboarding.makeItYours.background.none");
  // Prefer the clean 3-option segmented bar (`Compact`, `Default`/`Standard`, `Comfortable`) when those
  // presets exist, matching Settings and keeping the horizontal row balanced.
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
  const [dropDir, setDropDir] = useState<"down" | "up">("down");
  const [dropAlign, setDropAlign] = useState<"right" | "left">("right");
  const handleRef = useRef<HTMLDivElement | null>(null);
  const menuRef = useRef<HTMLDivElement | null>(null);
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
    fromHandle: boolean;
    previewNotified: boolean;
  } | null>(null);

  const computeDropPlacement = () => {
    const handle = handleRef.current;
    if (!handle) return;
    const hRect = handle.getBoundingClientRect();
    const menuW = menuRef.current?.offsetWidth || Math.min(640, window.innerWidth - 48);
    const menuH = menuRef.current?.offsetHeight || 548;
    const bottomLimit = window.innerHeight - Math.max(54, state.safeInsets.bottom + 48);
    const nextDir: "down" | "up" =
      hRect.bottom + 8 + menuH > bottomLimit && hRect.top - 8 - menuH >= Math.max(12, state.safeInsets.top + 8)
        ? "up"
        : "down";
    const nextAlign: "right" | "left" = hRect.right - menuW < 16 ? "left" : "right";
    setDropDir(nextDir);
    setDropAlign(nextAlign);
  };

  const handleTogglePanel = (nextHidden?: boolean) => {
    setPanelHidden((prev) => {
      const target = nextHidden ?? !prev;
      if (target) {
        send("setPersonalizePreviewOpen", { open: true });
      } else {
        computeDropPlacement();
      }
      send("playCue", { cue: "interact" });
      return target;
    });
  };

  const handleHidePanel = () => handleTogglePanel(true);

  useEffect(() => {
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key !== "Escape") return;
      e.preventDefault();
      e.stopPropagation();
      handleTogglePanel();
    };
    window.addEventListener("keydown", onKeyDown, true);
    return () => window.removeEventListener("keydown", onKeyDown, true);
  }, [send]);

  const beginDrag = (e: React.PointerEvent<HTMLDivElement>, fromHandle: boolean) => {
    if (e.button !== 0) return;
    if (!fromHandle && (e.target as HTMLElement | null)?.closest("button, input, a, [role='radio']")) return;
    const handle = handleRef.current;
    if (!handle) return;
    const hRect = handle.getBoundingClientRect();
    const mRect = !panelHidden ? menuRef.current?.getBoundingClientRect() : null;
    const boxLeft = mRect ? Math.min(hRect.left, mRect.left) : hRect.left;
    const boxRight = mRect ? Math.max(hRect.right, mRect.right) : hRect.right;
    const boxTop = mRect ? Math.min(hRect.top, mRect.top) : hRect.top;
    const boxBottom = mRect ? Math.max(hRect.bottom, mRect.bottom) : hRect.bottom;
    const baseLeft = boxLeft - dragOffset.x;
    const baseTop = boxTop - dragOffset.y;
    const boxW = boxRight - boxLeft;
    const boxH = boxBottom - boxTop;
    const margin = 14;
    const minX = margin - baseLeft;
    const maxX = Math.max(minX, window.innerWidth - margin - boxW - baseLeft);
    const minY = Math.max(margin, state.safeInsets.top + 8) - baseTop;
    const bottomPad = panelHidden
      ? Math.max(96, state.safeInsets.bottom + 90)
      : Math.max(50, state.safeInsets.bottom + 46);
    const maxY = Math.max(minY, window.innerHeight - bottomPad - boxH - baseTop);
    dragStateRef.current = {
      pointerId: e.pointerId,
      startX: e.clientX,
      startY: e.clientY,
      originX: dragOffset.x,
      originY: dragOffset.y,
      minX,
      maxX,
      minY,
      maxY,
      moved: false,
      fromHandle,
      previewNotified: Math.abs(dragOffset.x) > 12 || Math.abs(dragOffset.y) > 12,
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
    const fromHandle = drag.fromHandle;
    dragStateRef.current = null;
    setIsDragging(false);
    try {
      e.currentTarget.releasePointerCapture(e.pointerId);
    } catch {
      // ignore if already released
    }
    if (fromHandle && !wasDrag) {
      handleTogglePanel();
    }
  };

  const isMovedFromCenter = Math.abs(dragOffset.x) > 24 || Math.abs(dragOffset.y) > 24;

  return (
    <div
      className="imm-card-stage imm-yours-stage"
      data-panel-hidden={panelHidden}
      onPointerDown={(e) => {
        if (!panelHidden && e.target === e.currentTarget) {
          handleHidePanel();
        }
      }}
    >
      <div
        className="imm-yours-curtain"
        data-open={!panelHidden}
        data-drop={dropDir}
        data-align={dropAlign}
        data-dragging={isDragging}
        style={{ transform: `translate3d(${dragOffset.x}px, ${dragOffset.y}px, 0)` }}
      >
        <div
          ref={handleRef}
          role="button"
          tabIndex={0}
          aria-expanded={!panelHidden}
          aria-label={s.t(panelHidden ? "onboarding.immersive.yours.open" : "onboarding.immersive.yours.hide")}
          title={s.t(panelHidden ? "onboarding.immersive.yours.openHelp" : "onboarding.immersive.yours.hideHelp")}
          className="imm-yours-handle"
          data-dragging={isDragging}
          onPointerDown={(e) => beginDrag(e, true)}
          onPointerMove={moveDrag}
          onPointerUp={endDrag}
          onPointerCancel={endDrag}
          onDoubleClick={(e) => {
            e.stopPropagation();
            setDragOffset({ x: 0, y: 0 });
            setDropDir("down");
            setDropAlign("right");
          }}
          onKeyDown={(e) => {
            if (e.key === "Enter" || e.key === " ") {
              e.preventDefault();
              handleTogglePanel();
            }
          }}
        >
          <span className="imm-yours-pill-grip" aria-hidden="true">
            <svg width="8" height="12" viewBox="0 0 8 12" fill="none">
              <circle cx="2" cy="2" r="1.05" fill="currentColor" />
              <circle cx="6" cy="2" r="1.05" fill="currentColor" />
              <circle cx="2" cy="6" r="1.05" fill="currentColor" />
              <circle cx="6" cy="6" r="1.05" fill="currentColor" />
              <circle cx="2" cy="10" r="1.05" fill="currentColor" />
              <circle cx="6" cy="10" r="1.05" fill="currentColor" />
            </svg>
          </span>
          <svg
            className="imm-yours-pill-icon"
            width="14"
            height="14"
            viewBox="0 0 16 16"
            fill="none"
            aria-hidden="true"
          >
            <path
              d="M2.5 4.5H13.5M2.5 8H13.5M2.5 11.5H13.5"
              stroke="currentColor"
              strokeWidth="1.4"
              strokeLinecap="round"
            />
            <circle cx="5.5" cy="4.5" r="1.4" fill="var(--imm-bg-surface)" stroke="currentColor" strokeWidth="1.3" />
            <circle cx="10.5" cy="8" r="1.4" fill="var(--imm-bg-surface)" stroke="currentColor" strokeWidth="1.3" />
            <circle cx="7" cy="11.5" r="1.4" fill="var(--imm-bg-surface)" stroke="currentColor" strokeWidth="1.3" />
          </svg>
          <span className="imm-yours-pill-label">{s.t("onboarding.immersive.yours.customize")}</span>
          <span className="imm-yours-pill-badge">
            <span>
              {s.t(panelHidden ? "onboarding.immersive.yours.badgeOpen" : "onboarding.immersive.yours.badgeHide")}
            </span>
            <svg
              className="imm-yours-pill-chev"
              width="11"
              height="11"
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
          </span>
        </div>

        <div
          ref={menuRef}
          className="imm-glass-card imm-yours-card imm-yours-menu"
          data-open={!panelHidden}
          data-dragging={isDragging}
          aria-hidden={panelHidden}
          onPointerDown={(e) => beginDrag(e, false)}
          onPointerMove={moveDrag}
          onPointerUp={endDrag}
          onPointerCancel={endDrag}
        >
          <div className="imm-yours-head">
            <div className="imm-yours-head-row">
              <div className="imm-yours-head-copy">
                <h1 className="imm-yours-title">{s.t("onboarding.immersive.yours.title")}</h1>
                <p className="imm-yours-sub">{s.t("onboarding.immersive.yours.detail")}</p>
              </div>
              {isMovedFromCenter && (
                <button
                  type="button"
                  className="imm-yours-center-btn"
                  title={s.t("onboarding.immersive.yours.recenter")}
                  aria-label={s.t("onboarding.immersive.yours.recenter")}
                  onClick={() => {
                    setDragOffset({ x: 0, y: 0 });
                    setDropDir("down");
                    setDropAlign("right");
                  }}
                >
                  <svg width="13" height="13" viewBox="0 0 16 16" fill="none" aria-hidden="true">
                    <circle cx="8" cy="8" r="2.2" fill="currentColor" />
                    <path
                      d="M8 2V4.2M8 11.8V14M2 8H4.2M11.8 8H14"
                      stroke="currentColor"
                      strokeWidth="1.4"
                      strokeLinecap="round"
                    />
                  </svg>
                </button>
              )}
            </div>
          </div>

          <div className="imm-yours-divider" />

          <div className="imm-yours-section">
            <div className="imm-yours-label">{s.t("onboarding.immersive.yours.workflow")}</div>
            <div className="imm-wf-grid">
              <button
                type="button"
                className="imm-wf-card"
                data-active={state.workStyle === "gui"}
                onClick={() => send("setWorkStyle", { value: "gui" })}
              >
                <AgentsFirstMiniUI />
                <div className="imm-wf-copy">
                  <div className="imm-wf-name">{s.t("onboarding.makeItYours.work.gui")}</div>
                  <div className="imm-wf-desc">{s.t("onboarding.immersive.yours.agentsFirst.detail")}</div>
                </div>
              </button>
              <button
                type="button"
                className="imm-wf-card"
                data-active={state.workStyle === "terminal"}
                onClick={() => send("setWorkStyle", { value: "terminal" })}
              >
                <TerminalFirstMiniUI />
                <div className="imm-wf-copy">
                  <div className="imm-wf-name">{s.t("onboarding.makeItYours.work.terminal")}</div>
                  <div className="imm-wf-desc">{s.t("onboarding.immersive.yours.terminalFirst.detail")}</div>
                </div>
              </button>
            </div>
          </div>

          {visibleDensities.length > 0 && (
            <>
              <div className="imm-yours-divider" />
              <div className="imm-yours-inline-row">
                <div className="imm-yours-label">{s.t("onboarding.makeItYours.density.label")}</div>
                <div
                  className="imm-seg-control"
                  role="radiogroup"
                  aria-label={s.t("onboarding.makeItYours.density.label")}
                >
                  {visibleDensities.map((d) => (
                    <button
                      key={d.id}
                      type="button"
                      role="radio"
                      aria-checked={state.density === d.id}
                      className="imm-seg-btn"
                      data-active={state.density === d.id}
                      onClick={() => send("setDensity", { value: d.id })}
                    >
                      {DENSITY_NAME_KEYS[d.id.toLowerCase()] ? s.t(DENSITY_NAME_KEYS[d.id.toLowerCase()]!) : d.name}
                    </button>
                  ))}
                </div>
              </div>
            </>
          )}

          <div className="imm-yours-divider" />
          <div className="imm-yours-inline-row">
            <div className="imm-yours-label">{s.t("onboarding.immersive.yours.textSize")}</div>
            <div className="imm-textsize-slider-wrap">
              <button
                type="button"
                className="imm-textsize-a imm-textsize-a--sm"
                aria-label={s.t("onboarding.immersive.yours.textSmaller")}
                disabled={activeSizeIndex <= 0}
                onClick={() => selectSizeByIndex(activeSizeIndex - 1)}
              >
                A
              </button>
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
                  aria-label={s.t("onboarding.immersive.yours.textSize")}
                  aria-valuetext={s.format("onboarding.immersive.yours.points", String(displayPoints))}
                  min={0}
                  max={sizeChoices.length - 1}
                  step={1}
                  value={activeSizeIndex}
                  onChange={(e) => selectSizeByIndex(Number(e.target.value))}
                />
              </div>
              <button
                type="button"
                className="imm-textsize-a imm-textsize-a--lg"
                aria-label={s.t("onboarding.immersive.yours.textLarger")}
                disabled={activeSizeIndex >= sizeChoices.length - 1}
                onClick={() => selectSizeByIndex(activeSizeIndex + 1)}
              >
                A
              </button>
              <span className="imm-textsize-pt">
                {s.format("onboarding.immersive.yours.points", String(displayPoints))}
              </span>
            </div>
          </div>

          <div className="imm-yours-divider" />

          <div className="imm-yours-section">
            <div className="imm-yours-bg-head">
              <div className="imm-yours-label" style={{ marginBottom: 0 }}>
                {s.t("onboarding.makeItYours.background.label")}
              </div>
              <div className="imm-yours-bg-current">{activeBackgroundName}</div>
            </div>
            <div className="imm-bg-strip">
              {state.backgrounds.map((bg) => {
                const active = (bg.id ?? null) === (state.background ?? null);
                return (
                  <button
                    key={bg.name}
                    type="button"
                    className="imm-bg-tile-btn"
                    data-active={active}
                    title={bg.name}
                    onClick={() => send("setBackground", { value: bg.id ?? "" })}
                  >
                    <span className="imm-bg-tile">
                      {bg.preview ? (
                        <img src={bg.preview} alt={bg.name} />
                      ) : (
                        <span className="imm-bg-none-label">{s.t("onboarding.makeItYours.background.none")}</span>
                      )}
                    </span>
                    <span className="imm-bg-dot" />
                  </button>
                );
              })}
            </div>
          </div>

          <div className="imm-yours-actions">
            <button
              type="button"
              className="imm-primary-full"
              onMouseEnter={() => send("playCue", { cue: "hover" })}
              onClick={() => send("nextStage")}
            >
              <span>{s.t("onboarding.button.continue")}</span>
              <span className="imm-enter-cap" aria-hidden="true">
                ↵
              </span>
            </button>
            <button type="button" className="imm-quiet-link" onClick={() => send("resetMakeItYours")}>
              {s.t("onboarding.immersive.yours.reset")}
            </button>
          </div>
        </div>
      </div>

      <div className="imm-yours-bottom">
        <button
          type="button"
          className="imm-primary-pill imm-tour-next imm-yours-bottom-next"
          data-visible={panelHidden}
          tabIndex={panelHidden ? 0 : -1}
          aria-hidden={!panelHidden}
          onMouseEnter={() => send("playCue", { cue: "hover" })}
          onClick={() => send("nextStage")}
        >
          <span>{s.t("onboarding.button.continue")}</span>
          <span className="imm-enter-cap" aria-hidden="true">
            ↵
          </span>
        </button>
        <StepDots state={state} send={send} />
      </div>
    </div>
  );
}

// Plan names are product names; prices are US dollars, formatted for the app's language.
const ONBOARDING_PLANS = [
  { id: "next_plus", name: "cmux NEXT Plus", dollars: 20, vcpu: 4, memoryGB: 16 },
  { id: "next_pro", name: "cmux NEXT Pro", dollars: 50, vcpu: 8, memoryGB: 32 },
  { id: "next_max", name: "cmux NEXT Max", dollars: 200, vcpu: 32, memoryGB: 64 },
] as const;

function PricingWallStage({ state, send }: { state: ImmersivePayload; send: SendFn }) {
  const s = useImmersiveStrings();
  const dollars = intl.NumberFormat(s.language, { style: "currency", currency: "USD", maximumFractionDigits: 0 });
  return (
    <div className="imm-card-stage">
      <div className="imm-glass-card">
        <div className="imm-card-header">
          <img className="imm-card-icon" src={CMUX_DARK_ICON_DATA_URI} alt="cmux" />
          <h1 className="imm-card-title">{s.t("onboarding.immersive.plans.title")}</h1>
          <p className="imm-card-sub">{s.t("onboarding.immersive.plans.detail")}</p>
        </div>

        <div className="imm-row-list">
          {ONBOARDING_PLANS.map((plan) => (
            <div key={plan.id} className="imm-row">
              <div className="imm-row-left">
                <div>
                  <div className="imm-row-title">
                    {plan.name} · {s.format("onboarding.immersive.plans.perMonth", dollars.format(plan.dollars))}
                  </div>
                  <div className="imm-row-detail">
                    {s.format("onboarding.immersive.plans.machines", String(plan.vcpu), String(plan.memoryGB))}
                  </div>
                </div>
              </div>
              <button
                type="button"
                className="imm-subtle-capsule"
                aria-label={s.format("onboarding.immersive.plans.subscribeTo", plan.name)}
                onClick={() => send("openBilling", { plan: plan.id })}
              >
                {s.t("onboarding.immersive.plans.subscribe")}
              </button>
            </div>
          ))}
        </div>

        <div className="imm-perms-actions">
          <button
            type="button"
            className="imm-primary-full"
            onMouseEnter={() => send("playCue", { cue: "hover" })}
            onClick={() => send("nextStage")}
          >
            <span>{s.t("onboarding.immersive.plans.free")}</span>
            <span className="imm-enter-cap" aria-hidden="true">
              ↵
            </span>
          </button>
        </div>
      </div>

      <StepDots state={state} send={send} />
    </div>
  );
}

function CloudStage({ state, send }: { state: ImmersivePayload; send: SendFn }) {
  const s = useImmersiveStrings();
  return (
    <div className="imm-card-stage">
      <div className="imm-glass-card">
        <div className="imm-card-header">
          <img className="imm-card-icon" src={CMUX_DARK_ICON_DATA_URI} alt="cmux" />
          <h1 className="imm-card-title">cmux Cloud</h1>
          <p className="imm-card-sub">{s.t("onboarding.immersive.cloud.detail")}</p>
        </div>

        <div className="imm-row-list">
          <div className="imm-row">
            <div className="imm-row-left">
              <div>
                <div className="imm-row-title">{s.t("onboarding.immersive.cloud.account")}</div>
                <div className="imm-row-detail" data-ok={Boolean(state.isSignedInToCmux)}>
                  {s.t(
                    state.isSignedInToCmux
                      ? "onboarding.agents.auth.signedIn"
                      : "onboarding.immersive.cloud.signInDetail",
                  )}
                </div>
              </div>
            </div>
            {state.isSignedInToCmux ? (
              <span className="imm-status-ok">✓ {s.t("onboarding.immersive.ready")}</span>
            ) : (
              <button type="button" className="imm-subtle-capsule" onClick={() => send("cmuxSignIn")}>
                {s.t("onboarding.agents.signIn")}
              </button>
            )}
          </div>
        </div>

        <div className="imm-perms-actions">
          {state.isSignedInToCmux ? (
            <button
              type="button"
              className="imm-primary-full"
              onMouseEnter={() => send("playCue", { cue: "hover" })}
              onClick={() => send("nextStage")}
            >
              <span>{s.t("onboarding.button.continue")}</span>
              <span className="imm-enter-cap" aria-hidden="true">
                ↵
              </span>
            </button>
          ) : (
            <>
              <button
                type="button"
                className="imm-primary-full"
                onMouseEnter={() => send("playCue", { cue: "hover" })}
                onClick={() => send("cmuxSignIn")}
              >
                {s.t("onboarding.immersive.cloud.signIn")}
              </button>
              <button type="button" className="imm-quiet-link" onClick={() => send("nextStage")}>
                {s.t("onboarding.immersive.notNow")}
              </button>
            </>
          )}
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
  onLaunchingChange,
}: {
  state: ImmersivePayload;
  send: SendFn;
  onLaunchingChange?: (launching: boolean) => void;
}) {
  const [typedCount, setTypedCount] = useState(0);
  const [caretPhase, setCaretPhase] = useState<"hidden" | "typing" | "idle">("hidden");
  const [caretX, setCaretX] = useState(0);
  const [captionRevealed, setCaptionRevealed] = useState(false);
  const s = useImmersiveStrings();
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

    const reduced = window.matchMedia("(prefers-reduced-motion: reduce)").matches;
    if (reduced) {
      setLockupShiftX(0);
      setGlideReady(false);
      setTypedCount(PROMPT_LETTERS.length);
      setCaretX(measureCaretX(PROMPT_LETTERS.length));
      setCaretPhase("idle");
      setCaptionRevealed(true);
      return;
    }

    const lockupEl = lockupRef.current;
    const chevEl = chevRef.current;
    if (lockupEl && chevEl) {
      const lockupW = lockupEl.getBoundingClientRect().width;
      const chevW = chevEl.getBoundingClientRect().width;
      setLockupShiftX(Math.round((lockupW - chevW) * 0.5));
    } else {
      setLockupShiftX(0);
    }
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
    setCaretPhase("typing");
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

    chevEl.style.transition = "none";
    chevEl.style.animation = "none";
    wordEl.style.filter = "none";
    if (caretEl) caretEl.style.animation = "none";

    const gapPx = 15;
    const chevW = chevEl.getBoundingClientRect().width || 21.24;
    const totalEatDist = endX + gapPx + chevW + 8;
    const letterCenters = charRefs.current.map((el) => (el ? el.offsetLeft + el.offsetWidth * 0.45 : Infinity));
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

    // Beat 3: crisp blur-dissolve reveal for "Welcome to cmux", then brief hold before auto-chomp
    schedule(() => {
      setCaretPhase("idle");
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
          <div ref={lockupRef} className="imm-prompt-lockup" style={lockupStyle} data-launching={launching}>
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
          <h1 className="imm-finale-title">{s.t("onboarding.immersive.welcome.title")}</h1>
          <p className="imm-finale-sub">{s.t("onboarding.immersive.welcome.detail")}</p>
        </div>
      </div>

      <div className="imm-bottom-cta imm-finale-footer" style={{ paddingBottom: 8 }}>
        <StepDots state={state} send={send} />
      </div>
    </div>
  );
}
