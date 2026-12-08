import { useEffect, useLayoutEffect, useRef, useState, type CSSProperties } from "react";
import type { PageClient } from "../../shared/pageClient";
import { DENSITY_BODY_POINTS, checkedStep, samplePoints, textSizeChoices } from "../../../ui/textSize";
import { CMUX_DARK_ICON_DATA_URI, SplashBezelBounceStage } from "./SplashBezelBounceStage";
import realWorkflowAgentsImg from "./assets/real-workflow-agents.png";
import realWorkflowTerminalImg from "./assets/real-workflow-terminal.png";
import { MOTION_MS } from "../../../motion/scale.generated";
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
  /** Set while onboarding stepped aside for another app, panel or permission alert (System Settings, a sign-in). */
  handoffWait?: { reason: string; placement: string } | null;
}

const HANDOFF_WAIT_STEPS: Record<string, { where: string; step: string }> = {
  accessibility: { where: "System Settings", step: "Turn on cmux Computer Use under Accessibility." },
  screenRecording: {
    where: "System Settings",
    step: "Turn on cmux Computer Use under Screen & System Audio Recording.",
  },
  fullDiskAccess: { where: "System Settings", step: "Turn on cmux under Full Disk Access." },
  folderAccess: { where: "the folder window", step: "Choose the browser’s folder, then Allow Access." },
  importFiles: { where: "the file window", step: "Choose the files your browser exported." },
  passwordCSV: { where: "your browser", step: "Export your passwords, then choose the file." },
  passwordAuthorization: { where: "the password prompt", step: "Confirm with Touch ID or your Mac’s password." },
  agentSignIn: { where: "the sign-in window", step: "Finish signing in, then come back here." },
  externalLink: { where: "another app", step: "Come back here when you’re done." },
};

/** The card's line while the person is in another app, panel or prompt: what to do, where it opened, the way back. */
function HandoffWaitNote({ state, send }: { state: ImmersivePayload; send: SendFn }) {
  const wait = state.handoffWait;
  if (!wait) return null;
  const copy = HANDOFF_WAIT_STEPS[wait.reason] ?? HANDOFF_WAIT_STEPS.externalLink;
  const where =
    wait.placement === "otherDisplay"
      ? " It opened on your other display."
      : wait.placement === "followed"
        ? " This window moved to the display it opened on."
        : "";
  return (
    <div className="imm-settings-wait" role="status" aria-live="polite" data-placement={wait.placement}>
      <div className="imm-settings-wait-title">Waiting for you in {copy.where}</div>
      <div className="imm-settings-wait-detail">
        {copy.step}
        {where}
      </div>
      <button type="button" className="imm-quiet-link" onClick={() => send("handoffReturn")}>
        I’m Done
      </button>
    </div>
  );
  activeStages?: Array<{ stageIndex: number; label: string }>;
  mobileQRDataURI?: string | null;
  mobileQRURL?: string;
  isSignedInToCmux?: boolean;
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
  if (state.featureFlags.pricingWall) stages.push({ stageIndex: 8, label: "Plans" });
  if (state.featureFlags.cloud) stages.push({ stageIndex: 9, label: "Cloud" });
  stages.push({ stageIndex: 6, label: "Card" });
  return stages;
}

const PRACTICE_SHORTCUTS = [
  { id: "splitRight", keys: "⌘ D", label: "Split Right" },
  { id: "openBrowser", keys: "⇧ ⌘ L", label: "Open Browser" },
  { id: "splitDown", keys: "⇧ ⌘ D", label: "Split Down" },
  { id: "newSurface", keys: "⌃ `", label: "Open Terminal" },
] as const;

export function ImmersiveOnboardingRoot({ client, initial }: { client: PageClient; initial: ImmersivePayload }) {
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
  const canGoBack = state.stageIndex > 0;
  const classicImporting = state.classicImport?.phase === "importing";
  return (
    <div className="imm-left-controls">
      {canGoBack && (
        <button
          type="button"
          className="imm-skip-btn imm-back-btn"
          aria-label="Back"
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
          <span>Back</span>
        </button>
      )}
      <DevBarSlot state={state} send={send} />
    </div>
  );
}

function RightChrome({ state, send }: { state: ImmersivePayload; send: SendFn }) {
  return (
    <div className="imm-right-controls">
      <button
        type="button"
        className="imm-icon-btn"
        data-muted={state.isMuted}
        aria-label={state.isMuted ? "Unmute sound" : "Mute sound"}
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
          Skip
        </button>
      )}
    </div>
  );
}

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
  const classicImporting = state.classicImport?.phase === "importing";
  const stages = resolveActiveStages(state);
  return (
    <div className="imm-dots" role="navigation" aria-label="Onboarding steps">
      {stages.map((step, idx) => (
        <button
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
        </button>
      ))}
    </div>
  );
}

/* =========================================================================
 * Stage 2: Tour Top & Bottom HUDs (Gated Interactive Steps + Tactile Nudge)
 * ========================================================================= */

function TourTopHUD({ state, send }: { state: ImmersivePayload; send: SendFn }) {
  const [prevCopy, setPrevCopy] = useState<{
    key: number;
    counter: string;
    title: string;
    subtitle: string;
  } | null>(null);
  const lastBeatRef = useRef({
    beat: state.beat,
    counter: state.tourCounter,
    title: state.tourTitle,
    subtitle: state.tourSubtitle,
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
        title: state.tourTitle,
        subtitle: state.tourSubtitle,
      };
      const t = window.setTimeout(() => setPrevCopy(null), 320);
      return () => window.clearTimeout(t);
    }
    lastBeatRef.current = {
      beat: state.beat,
      counter: state.tourCounter,
      title: state.tourTitle,
      subtitle: state.tourSubtitle,
    };
  }, [state.beat, state.tourCounter, state.tourTitle, state.tourSubtitle]);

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
          {state.tourTitle}
        </h1>
      </div>

      <div className="imm-glass-slot imm-tour-sub-slot">
        {prevCopy && (
          <p key={`out-${prevCopy.key}`} className="imm-tour-sub imm-glass-out" aria-hidden="true">
            {prevCopy.subtitle}
          </p>
        )}
        <p key={`in-${state.beat}`} className="imm-tour-sub imm-glass-in imm-glass-sub">
          {state.tourSubtitle}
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

  const primaryLabel = isNudged ? state.nudgeMessage : isFinalBeat ? "Next" : isGated ? "Continue" : "Continue";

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
                    <span>{sc.label}</span>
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
              Skip step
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
  const visibleAgents = curateAgents(state.agents);
  return (
    <div className="imm-card-stage">
      <div className="imm-glass-card">
        <div className="imm-card-header">
          <img className="imm-card-icon" src={CMUX_DARK_ICON_DATA_URI} alt="cmux" />
          <h1 className="imm-card-title">Configure Your Agents</h1>
          <p className="imm-card-sub">cmux automatically detected your coding agents and CLIs.</p>
        </div>

        <div className="imm-row-list">
          {!state.agentsLoaded && visibleAgents.length === 0 ? (
            <div className="imm-row" style={{ justifyContent: "center", padding: "24px 14px" }}>
              <span className="imm-row-detail">Checking installed coding agents…</span>
            </div>
          ) : visibleAgents.length === 0 ? (
            <div className="imm-row" style={{ flexDirection: "column", padding: "20px 14px", textAlign: "center" }}>
              <span className="imm-row-title">No local agent CLIs detected yet</span>
              <span className="imm-row-detail">You can use Cloud agents or install Claude Code and Codex anytime.</span>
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
                      {agent.installState === "installing"
                        ? "Installing…"
                        : agent.installState === "failed"
                          ? "Install failed"
                          : !agent.installed
                            ? "Available to install"
                            : agent.signedIn
                              ? "Connected"
                              : "Installed"}
                    </div>
                  </div>
                </div>

                {agent.installState === "installing" ? (
                  <span className="imm-row-detail">Installing…</span>
                ) : !agent.installed ? (
                  <button
                    type="button"
                    className="imm-subtle-capsule"
                    onClick={() => send("agentInstall", { id: agent.id })}
                  >
                    Install
                  </button>
                ) : agent.signedIn ? (
                  <span className="imm-status-ok">✓ Ready</span>
                ) : (
                  <button
                    type="button"
                    className="imm-subtle-capsule"
                    onClick={() => send("agentSignIn", { id: agent.id })}
                  >
                    Sign In
                  </button>
                )}
              </div>
            ))
          )}
        </div>

        <div className="imm-row">
          <div>
            <div className="imm-row-title">Launch at Login</div>
            <div className="imm-row-detail">Keep your workspaces ready when macOS starts.</div>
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
          <span>Next</span>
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
  return (
    <div className="imm-card-stage">
      <div className="imm-glass-card imm-perms-card">
        <div className="imm-card-header">
          {(state.computerUseIcon || state.appIcon) && (
            <img className="imm-card-icon imm-perms-icon" src={state.computerUseIcon || state.appIcon || ""} alt="" />
          )}
          <h1 className="imm-card-title">Enable Computer Use</h1>
          <p className="imm-card-sub">Let agents see your screen, navigate windows, and click in your apps.</p>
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
              <div className="imm-perm-title">Accessibility</div>
              <div className="imm-perm-detail">Lets agents click and type in your apps</div>
            </div>
            {state.accessibilityGranted ? (
              <span className="imm-perm-done">
                Done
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
                Allow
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
              <div className="imm-perm-title">Screenshots</div>
              <div className="imm-perm-detail">Lets agents see the window they work in</div>
            </div>
            {state.screenRecordingGranted ? (
              <span className="imm-perm-done">
                Done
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
                Allow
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
              <span>Continue</span>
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
                Open Settings
              </button>
              <button type="button" className="imm-quiet-link" onClick={() => send("nextStage")}>
                Not Now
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
  const qrUrl = state.mobileQRURL || "https://cmux.com/ios";
  return (
    <div className="imm-card-stage">
      <div className="imm-glass-card">
        <div className="imm-card-header">
          <img className="imm-card-icon" src={CMUX_DARK_ICON_DATA_URI} alt="cmux" />
          <h1 className="imm-card-title">cmux on iPhone</h1>
          <p className="imm-card-sub">
            Scan with your iPhone camera to join the cmux TestFlight beta and follow agents away from your desk.
          </p>
        </div>

        <div className="imm-row imm-qr-box">
          {state.mobileQRDataURI && (
            <img className="imm-qr-img" src={state.mobileQRDataURI} alt={`QR code for ${qrUrl}`} />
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
            <span>Continue</span>
            <span className="imm-enter-cap" aria-hidden="true">
              ↵
            </span>
          </button>
          <button type="button" className="imm-quiet-link" onClick={() => send("nextStage")}>
            Not Now
          </button>
        </div>
      </div>

      <StepDots state={state} send={send} />
    </div>
  );
}

const IMPORT_KIND_LABELS: Record<string, string> = {
  bookmarks: "Bookmarks",
  history: "History",
  openTabs: "Open Tabs",
  extensions: "Extensions",
  cookies: "Sign-ins",
  searchEngines: "Search Engines",
  passwords: "Passwords",
};

function formatImportCounts(counts?: ImmersiveImporterCounts | null): string {
  if (!counts) return "";
  const parts: string[] = [];
  if (counts.bookmarks > 0) parts.push(`${counts.bookmarks.toLocaleString()} bookmarks`);
  if (counts.history > 0) parts.push(`${counts.history.toLocaleString()} history`);
  if (counts.openTabs > 0) parts.push(`${counts.openTabs.toLocaleString()} tabs`);
  if (counts.extensions > 0) parts.push(`${counts.extensions.toLocaleString()} extensions`);
  if (counts.cookies > 0) parts.push(`${counts.cookies.toLocaleString()} sign-ins`);
  if (counts.passwords > 0) parts.push(`${counts.passwords.toLocaleString()} passwords`);
  if (counts.searchEngines > 0) parts.push(`${counts.searchEngines.toLocaleString()} search engines`);
  return parts.join(" · ");
}

const darkTemplateCache = new Map<string, boolean>();

function useDarkTemplateIcons(rows: ImmersiveImporterRow[]): Set<string> {
  const [darkSrcs, setDarkSrcs] = useState<Set<string>>(() => {
    const init = new Set<string>();
    for (const [k, v] of darkTemplateCache) if (v) init.add(k);
    return init;
  });

  const srcKey = rows
    .map((r) => r.icon?.src ?? "")
    .filter(Boolean)
    .join("|");

  useEffect(() => {
    let cancelled = false;
    const urls = Array.from(new Set(rows.map((r) => r.icon?.src).filter((s): s is string => Boolean(s))));
    for (const url of urls) {
      if (darkTemplateCache.has(url)) continue;
      const img = new Image();
      img.onload = () => {
        if (cancelled) return;
        const canvas = document.createElement("canvas");
        const w = Math.min(32, img.naturalWidth || 30);
        const h = Math.min(32, img.naturalHeight || 30);
        canvas.width = w;
        canvas.height = h;
        const ctx = canvas.getContext("2d");
        if (!ctx) return;
        ctx.drawImage(img, 0, 0, w, h);
        const data = ctx.getImageData(0, 0, w, h).data;
        let maxChan = 0;
        let opaqueCount = 0;
        for (let i = 0; i < data.length; i += 4) {
          if (data[i + 3] > 24) {
            opaqueCount += 1;
            const m = Math.max(data[i], data[i + 1], data[i + 2]);
            if (m > maxChan) maxChan = m;
          }
        }
        const isDark = opaqueCount > 0 && maxChan < 24;
        darkTemplateCache.set(url, isDark);
        if (isDark) {
          setDarkSrcs((prev) => {
            if (prev.has(url)) return prev;
            const next = new Set(prev);
            next.add(url);
            return next;
          });
        }
      };
      img.src = url;
    }
    return () => {
      cancelled = true;
    };
  }, [srcKey]);

  return darkSrcs;
}

const NON_BROWSER_IMPORT_IDS = new Set(["chatgpt", "claude", "chatgptclassic"]);
const NON_BROWSER_IMPORT_NAMES = new Set([
  "chatgpt",
  "chatgpt classic",
  "claude",
  "capy",
  "cursor",
  "discord",
  "slack",
  "visual studio code",
  "vs code",
  "code",
  "notion",
  "linear",
  "figma",
  "spotify",
  "obsidian",
  "windsurf",
  "codex",
  "electron",
]);

function isActualWebBrowserRow(row: ImmersiveImporterRow): boolean {
  const id = (row.browser ?? row.id ?? "").toLowerCase();
  if (id.startsWith("found.") || NON_BROWSER_IMPORT_IDS.has(id)) return false;
  const name = row.browserName.trim().toLowerCase();
  if (NON_BROWSER_IMPORT_NAMES.has(name)) return false;
  return true;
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
  const { phase, progress, workspaces, settingsOnly, message } = classic;
  const pct = Math.max(0, Math.min(100, Math.round(progress * 100)));
  const doneDetail = settingsOnly
    ? "Classic settings imported"
    : workspaces === 0
      ? message || "Classic import complete"
      : workspaces === 1
        ? "Imported 1 workspace and settings"
        : `Imported ${workspaces} workspaces and settings`;
  const hasCaveat =
    phase === "done" &&
    workspaces > 0 &&
    Boolean(message) &&
    (message!.includes("Cloud VM") || message!.includes("SSH") || message!.includes("scrollback") || message!.includes("stay in classic"));

  return (
    <div className="imm-classic-card" data-phase={phase}>
      <div className="imm-classic-row">
        <div className="imm-row-left">
          <img className="imm-import-browser-icon" src={CMUX_DARK_ICON_DATA_URI} alt="" />
          <div className="imm-import-row-copy">
            <div className="imm-row-title">cmux Classic</div>
            {phase === "available" && (
              <div className="imm-row-detail">Workspaces, tabs, splits, groups, settings, and chats</div>
            )}
            {phase === "importing" && (
              <div className="imm-row-detail">Importing workspaces and settings…</div>
            )}
            {phase === "done" && (
              <div className="imm-row-detail" data-ok="true">
                {doneDetail}
              </div>
            )}
            {phase === "alreadyImported" && (
              <div className="imm-row-detail" data-ok="true">
                Workspaces and settings are already here
              </div>
            )}
            {phase === "classicRunning" && (
              <div className="imm-row-detail imm-classic-warn">
                {message || "Quit cmux Classic first so its latest session can be imported."}
              </div>
            )}
            {phase === "failed" && (
              <div className="imm-row-detail imm-classic-err">
                {message || "Couldn’t import from cmux Classic."}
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
            Import
          </button>
        ) : phase === "importing" ? (
          <span className="imm-row-detail">{pct > 0 ? `${pct}%` : "Importing…"}</span>
        ) : phase === "done" ? (
          <span className="imm-status-ok">✓ Done</span>
        ) : phase === "alreadyImported" ? (
          <span className="imm-status-ok">✓ Imported</span>
        ) : (
          // retry-prompt-ok: importing cmux Classic opens saved pages, connects SSH hosts, and resumes chats only on explicit person click
          <button type="button" className="imm-subtle-capsule" onClick={() => send("importClassic")}>
            Import
          </button>
        )}
      </div>

      {phase === "available" && (
        <div className="imm-classic-consent">Opens saved pages, reconnects SSH hosts, and resumes chats.</div>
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
  const imp = state.importer;
  const classic = state.classicImport ?? null;
  const showClassic = classic != null && VISIBLE_CLASSIC_PHASES.has(classic.phase);
  const classicImporting = classic?.phase === "importing";
  const phase = imp?.phase ?? "detecting";
  const rows = (imp?.rows ?? []).filter(isActualWebBrowserRow);
  const darkTemplateSrcs = useDarkTemplateIcons(rows);
  const canStart = Boolean(state.importerCanStart);
  const editable = imp?.editable ?? false;
  const kinds = imp?.kinds ?? [];
  const kindChoices = imp?.kindChoices ?? [];
  const historySelected = kinds.includes("history");
  const isFinished = phase === "finished";
  const isImporting = phase === "importing";
  const isDetecting = phase === "detecting" || phase === "idle";
  const access = phase === "explainingAccess" ? (imp?.access ?? null) : null;
  const consent = phase === "confirmingPasswords" ? (imp?.consent ?? null) : null;

  const summaryText = isFinished ? formatImportCounts(imp?.summary?.counts) : "";

  const isTemplateIcon = (icon?: { src: string; template: boolean } | null) =>
    Boolean(icon && (icon.template || darkTemplateSrcs.has(icon.src)));

  const uniqueBrowserIcons: Array<{ name: string; src: string }> = [];
  const seenBrowsers = new Set<string>();
  for (const row of rows) {
    if (row.icon?.src && !isTemplateIcon(row.icon) && !seenBrowsers.has(row.browserName)) {
      seenBrowsers.add(row.browserName);
      uniqueBrowserIcons.push({ name: row.browserName, src: row.icon.src });
    }
  }

  const renderBrowserIcon = (icon?: { src: string; template: boolean } | null) => {
    if (!icon?.src) {
      return <span className="imm-import-browser-icon imm-import-icon-ph" />;
    }
    if (isTemplateIcon(icon)) {
      return (
        <span className="imm-import-browser-icon imm-import-icon-template-wrap" aria-hidden="true">
          <span
            className="imm-import-icon-template"
            style={{
              WebkitMaskImage: `url("${icon.src}")`,
              maskImage: `url("${icon.src}")`,
            }}
          />
        </span>
      );
    }
    return <img className="imm-import-browser-icon" src={icon.src} alt="" />;
  };

  const heroBrowserIcons = uniqueBrowserIcons.slice(0, 4);
  const fanSlot = (index: number, count: number): { x: number; y: number; rot: number; scale: number; z: number } => {
    if (count <= 1) return { x: 0, y: 0, rot: 0, scale: 1.08, z: 2 };
    if (count === 2) {
      return index === 0 ? { x: -17, y: 2, rot: -10, scale: 0.96, z: 1 } : { x: 17, y: -1, rot: 8, scale: 1.02, z: 2 };
    }
    if (count === 3) {
      return [
        { x: -29, y: 5, rot: -14, scale: 0.9, z: 1 },
        { x: 0, y: -3, rot: 0, scale: 1.04, z: 3 },
        { x: 29, y: 5, rot: 14, scale: 0.9, z: 2 },
      ][index];
    }
    return [
      { x: -43, y: 7, rot: -16, scale: 0.88, z: 1 },
      { x: -15, y: -2, rot: -5.5, scale: 1.0, z: 3 },
      { x: 15, y: -2, rot: 5.5, scale: 1.0, z: 4 },
      { x: 43, y: 7, rot: 16, scale: 0.88, z: 2 },
    ][index];
  };

  return (
    <div className="imm-card-stage">
      <div className="imm-glass-card imm-import-card">
        <div className="imm-card-header">
          {heroBrowserIcons.length > 0 ? (
            <div className="imm-import-icon-stack" aria-hidden="true">
              {heroBrowserIcons.map((b, i) => {
                const slot = fanSlot(i, heroBrowserIcons.length);
                return (
                  <img
                    key={b.name}
                    className="imm-import-stack-icon"
                    src={b.src}
                    alt=""
                    style={
                      {
                        "--fan-x": `${slot.x}px`,
                        "--fan-y": `${slot.y}px`,
                        "--fan-rot": `${slot.rot}deg`,
                        "--fan-scale": slot.scale,
                        "--fan-x-hover": `${(slot.x * 1.18).toFixed(1)}px`,
                        "--fan-rot-hover": `${(slot.rot * 1.15).toFixed(1)}deg`,
                        zIndex: slot.z,
                      } as CSSProperties
                    }
                  />
                );
              })}
            </div>
          ) : (
            <img className="imm-card-icon" src={CMUX_DARK_ICON_DATA_URI} alt="cmux" />
          )}
          <h1 className="imm-card-title">{showClassic ? "Import Your Data" : "Import Browser Data"}</h1>
          <p className="imm-card-sub">
            {showClassic
              ? "Bring your cmux Classic workspaces, settings, and browser data into cmux 2.0."
              : "Bring your history, bookmarks, extensions, and sign-ins into cmux's built-in browser."}
          </p>
        </div>

        {access ? (
          <div className="imm-import-explainer">
            <div className="imm-import-explainer-title">Allow access to {access.browserName}</div>
            <p className="imm-import-explainer-copy">
              macOS asks you to grant folder access before cmux can read your {access.browserName} profile. Click
              Continue, then choose this folder in the open panel:
            </p>
            <div className="imm-import-folder">{access.folder}</div>
            {access.notGranted && (
              <div className="imm-import-note">Folder access was not granted. Choose the folder above to continue.</div>
            )}
          </div>
        ) : consent ? (
          <div className="imm-import-explainer">
            <div className="imm-import-explainer-title">Unlock Saved Passwords</div>
            <p className="imm-import-explainer-copy">
              macOS Keychain will ask permission to read{" "}
              {consent.keychainItems.length > 0 ? consent.keychainItems.join(", ") : "your browser passwords"}
              {consent.includesFirefox ? " (and Firefox logins)" : ""}.
            </p>
            {consent.denied && (
              <div className="imm-import-note">
                Keychain authorization was canceled. You can retry or skip passwords.
              </div>
            )}
            <div className="imm-import-explainer-links">
              <button
                type="button"
                className="imm-quiet-link"
                disabled={consent.authorizing}
                onClick={() => send("importSkipPasswords")}
              >
                Import without passwords
              </button>
              {imp?.offersPasswordCSV && (
                <button type="button" className="imm-quiet-link" onClick={() => send("importPasswordsCSV")}>
                  Import Passwords CSV…
                </button>
              )}
            </div>
          </div>
        ) : (
          <>
            {showClassic && classic && <ClassicImportCard classic={classic} send={send} />}

            {(!showClassic || rows.length > 0 || isDetecting) && (
              <div className="imm-row-list imm-import-list">
                {isDetecting && rows.length === 0 ? (
                  <div className="imm-row" style={{ justifyContent: "center", padding: "24px 14px" }}>
                    <span className="imm-row-detail">Checking installed browsers…</span>
                  </div>
                ) : rows.length === 0 ? (
                  <div className="imm-row" style={{ flexDirection: "column", padding: "20px 14px", textAlign: "center" }}>
                    <span className="imm-row-title">No browser profiles detected</span>
                    <span className="imm-row-detail">You can import exported bookmarks or history files anytime.</span>
                  </div>
                ) : (
                rows.slice(0, 64).map((row) => {
                  if (row.kind === "awaiting") {
                    return (
                      <div key={`awaiting:${row.browser}`} className="imm-row">
                        <div className="imm-row-left">
                          {renderBrowserIcon(row.icon)}
                          <div>
                            <div className="imm-row-title">{row.browserName}</div>
                            <div className="imm-row-detail">Folder access needed</div>
                          </div>
                        </div>
                        <button
                          type="button"
                          className="imm-subtle-capsule"
                          onClick={() => send("importAskAccess", { browser: row.browser })}
                        >
                          Allow Access…
                        </button>
                      </div>
                    );
                  }

                  const rowState = row.state?.kind ?? "idle";
                  const needsFDA = Boolean(row.needsFullDiskAccess) && rowState === "idle";
                  const checked = Boolean(row.checked);
                  const rowDetail =
                    rowState === "done"
                      ? formatImportCounts(row.state?.counts) || "Imported"
                      : rowState === "importing"
                        ? `Importing ${IMPORT_KIND_LABELS[row.state?.dataKind ?? ""] ?? "data"}…`
                        : rowState === "waiting"
                          ? "Waiting…"
                          : rowState === "failed"
                            ? row.state?.reason || "Could not import"
                            : needsFDA
                              ? "Needs Full Disk Access"
                              : row.profileName || "Default profile";

                  const rowInteractive = editable && !needsFDA && rowState === "idle";
                  return (
                    <div
                      key={row.id ?? row.browserName}
                      className="imm-row imm-import-profile-row"
                      data-checked={checked}
                      data-interactive={rowInteractive}
                      onClick={() => {
                        if (rowInteractive && row.id) {
                          send("importToggleProfile", { id: row.id });
                        }
                      }}
                    >
                      <div className="imm-row-left">
                        <span className="imm-import-icon-wrap">
                          {renderBrowserIcon(row.icon)}
                          {row.avatar?.src && <img className="imm-import-avatar" src={row.avatar.src} alt="" />}
                        </span>
                        <div className="imm-import-row-copy">
                          <div className="imm-row-title">{row.browserName}</div>
                          <div className="imm-row-detail" data-ok={rowState === "done"}>
                            {rowDetail}
                          </div>
                        </div>
                      </div>

                      {needsFDA ? (
                        <button
                          type="button"
                          className="imm-subtle-capsule"
                          onClick={(e) => {
                            e.stopPropagation();
                            send("importOpenFullDiskAccess");
                          }}
                        >
                          Open Settings
                        </button>
                      ) : rowState === "done" ? (
                        <span className="imm-status-ok">✓ Done</span>
                      ) : rowState === "importing" || rowState === "waiting" ? (
                        <span className="imm-row-detail">Importing…</span>
                      ) : rowState === "failed" ? (
                        <span className="imm-import-err">Failed</span>
                      ) : (
                        <button
                          type="button"
                          role="checkbox"
                          aria-checked={checked}
                          aria-label={`Import from ${row.browserName}`}
                          disabled={!editable}
                          className="imm-import-check"
                          data-checked={checked}
                          onClick={(e) => {
                            e.stopPropagation();
                            if (row.id) send("importToggleProfile", { id: row.id });
                          }}
                        >
                          {checked && (
                            <svg
                              width="11"
                              height="11"
                              viewBox="0 0 16 16"
                              fill="none"
                              stroke="currentColor"
                              strokeWidth="2.4"
                              strokeLinecap="round"
                              strokeLinejoin="round"
                            >
                              <path d="M3.5 8.4L6.6 11.5L12.6 4.8" />
                            </svg>
                          )}
                        </button>
                      )}
                    </div>
                  );
                })
              )}
              </div>
            )}

            {kindChoices.length > 0 && rows.length > 0 && (
              <div className="imm-import-kinds" role="group" aria-label="Data to import">
                {kindChoices.map((kind) => {
                  const active = kinds.includes(kind);
                  return (
                    <button
                      key={kind}
                      type="button"
                      role="checkbox"
                      aria-checked={active}
                      className="imm-import-kind-pill"
                      data-active={active}
                      disabled={!editable}
                      onClick={() => send("importToggleKind", { kind })}
                    >
                      <span className="imm-import-kind-box" data-checked={active} aria-hidden="true">
                        {active && (
                          <svg
                            width="10"
                            height="10"
                            viewBox="0 0 16 16"
                            fill="none"
                            stroke="currentColor"
                            strokeWidth="2.5"
                            strokeLinecap="round"
                            strokeLinejoin="round"
                          >
                            <path d="M3.5 8.4L6.6 11.5L12.6 4.8" />
                          </svg>
                        )}
                      </span>
                      <span>{IMPORT_KIND_LABELS[kind] ?? kind}</span>
                    </button>
                  );
                })}
              </div>
            )}

            {rows.length > 0 && (
              <div className="imm-row imm-import-sync-row" data-disabled={!historySelected}>
                <div>
                  <div className="imm-row-title">Keep history in sync</div>
                  <div className="imm-row-detail">Automatically mirror new browser history into cmux.</div>
                </div>
                <button
                  type="button"
                  role="switch"
                  aria-checked={Boolean(imp?.keepsHistoryInSync)}
                  disabled={!editable || !historySelected}
                  className="imm-switch"
                  data-on={Boolean(imp?.keepsHistoryInSync) && historySelected}
                  onClick={() => send("importToggleKeepInSync")}
                >
                  <span className="imm-switch-thumb" />
                </button>
              </div>
            )}

            {isFinished && (
              <div className="imm-import-summary">
                {summaryText ? `Imported ${summaryText}.` : "Browser import complete."}
              </div>
            )}
            {phase === "failed" && imp?.failure && <div className="imm-import-note">{imp.failure}</div>}
          </>
        )}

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
                <span>{access.requesting ? "Waiting for folder…" : "Continue"}</span>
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
                Back to browsers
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
                <span>{consent.authorizing ? "Authorizing…" : "Begin Importing"}</span>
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
                Back to browsers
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
                <span>{classicImporting ? "Importing cmux Classic…" : isImporting ? "Importing…" : "Import Selected"}</span>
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
                  Import from Files…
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
                  {classic?.phase === "done" ? "Continue" : "Skip for now"}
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
                <span>{classicImporting ? "Importing cmux Classic…" : isDetecting ? "Checking Browsers…" : "Continue"}</span>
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
                  Import from Files…
                </button>
              )}
            </>
          )}
        </div>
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

function PersonalizeStage({ state, send }: { state: ImmersivePayload; send: SendFn }) {
  const activeBackgroundName =
    state.backgrounds.find((bg) => (bg.id ?? null) === (state.background ?? null))?.name ?? "None";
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
          aria-label={panelHidden ? "Open Make cmux yours" : "Hide Make cmux yours"}
          title={
            panelHidden ? "Click to open Make cmux yours · Drag to move" : "Click to hide & preview cmux · Drag to move"
          }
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
          <span className="imm-yours-pill-label">Customize cmux</span>
          <span className="imm-yours-pill-badge">
            <span>{panelHidden ? "Open" : "Hide"}</span>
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
                <h1 className="imm-yours-title">Make cmux yours</h1>
                <p className="imm-yours-sub">You can change any of these later in Settings.</p>
              </div>
              {isMovedFromCenter && (
                <button
                  type="button"
                  className="imm-yours-center-btn"
                  title="Recenter panel"
                  aria-label="Recenter panel"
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
            <div className="imm-yours-label">Workflow</div>
            <div className="imm-wf-grid">
              <button
                type="button"
                className="imm-wf-card"
                data-active={state.workStyle === "gui"}
                onClick={() => send("setWorkStyle", { value: "gui" })}
              >
                <AgentsFirstMiniUI />
                <div className="imm-wf-copy">
                  <div className="imm-wf-name">Agents First</div>
                  <div className="imm-wf-desc">⌘T starts a new chat</div>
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
                  <div className="imm-wf-name">Terminal First</div>
                  <div className="imm-wf-desc">⌘T opens a terminal</div>
                </div>
              </button>
            </div>
          </div>

          {visibleDensities.length > 0 && (
            <>
              <div className="imm-yours-divider" />
              <div className="imm-yours-inline-row">
                <div className="imm-yours-label">Density</div>
                <div className="imm-seg-control" role="radiogroup" aria-label="Density">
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
                      {d.name === "Default" ? "Standard" : d.name}
                    </button>
                  ))}
                </div>
              </div>
            </>
          )}

          <div className="imm-yours-divider" />
          <div className="imm-yours-inline-row">
            <div className="imm-yours-label">Text size</div>
            <div className="imm-textsize-slider-wrap">
              <button
                type="button"
                className="imm-textsize-a imm-textsize-a--sm"
                aria-label="Smaller text size"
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
                  aria-label="Text size"
                  aria-valuetext={`${displayPoints} pt`}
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
                aria-label="Larger text size"
                disabled={activeSizeIndex >= sizeChoices.length - 1}
                onClick={() => selectSizeByIndex(activeSizeIndex + 1)}
              >
                A
              </button>
              <span className="imm-textsize-pt">{displayPoints} pt</span>
            </div>
          </div>

          <div className="imm-yours-divider" />

          <div className="imm-yours-section">
            <div className="imm-yours-bg-head">
              <div className="imm-yours-label" style={{ marginBottom: 0 }}>
                Background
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
                        <span className="imm-bg-none-label">None</span>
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
              <span>Continue</span>
              <span className="imm-enter-cap" aria-hidden="true">
                ↵
              </span>
            </button>
            <button type="button" className="imm-quiet-link" onClick={() => send("resetMakeItYours")}>
              Reset to Defaults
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
          <span>Continue</span>
          <span className="imm-enter-cap" aria-hidden="true">
            ↵
          </span>
        </button>
        <StepDots state={state} send={send} />
      </div>
    </div>
  );
}

const ONBOARDING_PLANS = [
  { id: "next_plus", name: "cmux NEXT Plus", price: "$20 / mo", detail: "4 vCPU, 16 GB Cloud machines" },
  { id: "next_pro", name: "cmux NEXT Pro", price: "$50 / mo", detail: "8 vCPU, 32 GB Cloud machines" },
  { id: "next_max", name: "cmux NEXT Max", price: "$200 / mo", detail: "32 vCPU, 64 GB Cloud machines" },
] as const;

function PricingWallStage({ state, send }: { state: ImmersivePayload; send: SendFn }) {
  return (
    <div className="imm-card-stage">
      <div className="imm-glass-card">
        <div className="imm-card-header">
          <img className="imm-card-icon" src={CMUX_DARK_ICON_DATA_URI} alt="cmux" />
          <h1 className="imm-card-title">Choose Your Plan</h1>
          <p className="imm-card-sub">
            Use local agents free on your Mac, or upgrade for Cloud machines and included models.
          </p>
        </div>

        <div className="imm-row-list">
          {ONBOARDING_PLANS.map((plan) => (
            <div key={plan.id} className="imm-row">
              <div className="imm-row-left">
                <div>
                  <div className="imm-row-title">
                    {plan.name} · {plan.price}
                  </div>
                  <div className="imm-row-detail">{plan.detail}</div>
                </div>
              </div>
              <button
                type="button"
                className="imm-subtle-capsule"
                aria-label={`Subscribe to ${plan.name}`}
                onClick={() => send("openBilling", { plan: plan.id })}
              >
                Subscribe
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
            <span>Continue with Free</span>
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
  return (
    <div className="imm-card-stage">
      <div className="imm-glass-card">
        <div className="imm-card-header">
          <img className="imm-card-icon" src={CMUX_DARK_ICON_DATA_URI} alt="cmux" />
          <h1 className="imm-card-title">cmux Cloud</h1>
          <p className="imm-card-sub">
            Run agents on remote Linux machines, sync sessions across devices, and keep work going while your Mac sleeps.
          </p>
        </div>

        <div className="imm-row-list">
          <div className="imm-row">
            <div className="imm-row-left">
              <div>
                <div className="imm-row-title">Cloud account</div>
                <div className="imm-row-detail" data-ok={Boolean(state.isSignedInToCmux)}>
                  {state.isSignedInToCmux ? "Signed in" : "Sign in to start Cloud machines"}
                </div>
              </div>
            </div>
            {state.isSignedInToCmux ? (
              <span className="imm-status-ok">✓ Ready</span>
            ) : (
              <button type="button" className="imm-subtle-capsule" onClick={() => send("cmuxSignIn")}>
                Sign In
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
              <span>Continue</span>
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
                Sign In to cmux Cloud
              </button>
              <button type="button" className="imm-quiet-link" onClick={() => send("nextStage")}>
                Not Now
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
          <h1 className="imm-finale-title">Welcome to cmux</h1>
          <p className="imm-finale-sub">You&apos;re all set. Start your first agent session.</p>
        </div>
      </div>

      <div className="imm-bottom-cta imm-finale-footer" style={{ paddingBottom: 8 }}>
        <StepDots state={state} send={send} />
      </div>
    </div>
  );
}
