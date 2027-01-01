import { useCallback, useEffect, useRef, useState, type CSSProperties } from "react";
import { Button } from "../../../ui/Button";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { Tooltip } from "../../../ui/Tooltip";
import type { Strings } from "../../shared/i18n";
import type { ImmersivePayload } from "./ImmersiveOnboarding";
import { tr, trFormat } from "./immStrings";
import { resolveActiveStages, useIdleCtaShake } from "./immersiveStageShared";

export type ImmersiveSendFn = (action: string, extra?: Record<string, unknown>) => void;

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

function TheaterTrafficLights({ send, strings }: { send: ImmersiveSendFn; strings: Strings }) {
  const closeLabel = tr(strings, "onboarding.button.close", "Close");
  const minLabel = tr(strings, "onboarding.button.minimize", "Minimize");
  return (
    <div className="imm-theater-lights">
      <Tooltip label={closeLabel}>
        <Button
          bare
          type="button"
          className="imm-theater-light imm-theater-light-close"
          aria-label={closeLabel}
          onClick={() => send("finish", { completed: false })}
        >
          <svg
            className="imm-theater-light-glyph"
            width="6"
            height="6"
            viewBox="0 0 8 8"
            fill="none"
            aria-hidden="true"
          >
            <path d="M1.5 1.5L6.5 6.5M6.5 1.5L1.5 6.5" stroke="currentColor" strokeWidth="1.45" strokeLinecap="round" />
          </svg>
        </Button>
      </Tooltip>
      <Tooltip label={minLabel}>
        <Button
          bare
          type="button"
          className="imm-theater-light imm-theater-light-min"
          aria-label={minLabel}
          onClick={() => send("minimizeTheater")}
        >
          <svg
            className="imm-theater-light-glyph"
            width="6"
            height="6"
            viewBox="0 0 8 8"
            fill="none"
            aria-hidden="true"
          >
            <path d="M1.25 4H6.75" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" />
          </svg>
        </Button>
      </Tooltip>
      <span className="imm-theater-light imm-theater-light-dim" aria-hidden="true" />
    </div>
  );
}

export function LeftChrome({
  state,
  send,
  strings,
}: {
  state: ImmersivePayload;
  send: ImmersiveSendFn;
  strings: Strings;
}) {
  const postDemoStages = resolveActiveStages(state).filter((step) => step.stageIndex !== 0 && step.stageIndex !== 1);
  const postDemoIdx = postDemoStages.findIndex((step) => step.stageIndex === state.stageIndex);
  const canGoBack = state.stageIndex !== 6 && postDemoIdx > 0;
  const backLabel = tr(strings, "onboarding.button.back", "Back");
  return (
    <div className="imm-left-controls">
      <TheaterTrafficLights send={send} strings={strings} />
      {canGoBack && (
        <Button
          bare
          type="button"
          className="imm-skip-btn imm-back-btn"
          aria-label={backLabel}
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
    </div>
  );
}

export function RightChrome({
  state,
  send,
  strings,
}: {
  state: ImmersivePayload;
  send: ImmersiveSendFn;
  strings: Strings;
}) {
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
        <Button bare type="button" className="imm-skip-btn" onClick={() => send("finish", { completed: false })}>
          {tr(strings, "onboarding.button.skip", "Skip")}
        </Button>
      )}
    </div>
  );
}

export function LanguageButton({
  state,
  send,
  strings,
  className,
  style,
  fading,
}: {
  state: ImmersivePayload;
  send: ImmersiveSendFn;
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

export function StepDots({ state, send }: { state: ImmersivePayload; send: ImmersiveSendFn }) {
  if (state.stageIndex === 0 || state.stageIndex === 1) return null;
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
          onClick={() => send("goTo", { stageIndex: step.stageIndex })}
        >
          <span className="imm-dot" />
        </Button>
      ))}
    </div>
  );
}

export function TourTopHUD({
  state,
  send,
  strings,
}: {
  state: ImmersivePayload;
  send: ImmersiveSendFn;
  strings: Strings;
}) {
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
  const [lastBeat, setLastBeat] = useState(() => ({
    beat: state.beat,
    counter: state.tourCounter,
    title: resolvedTitle,
    subtitle: resolvedSubtitle,
  }));
  if (lastBeat.beat !== state.beat) {
    setPrevCopy({
      key: lastBeat.beat,
      counter: lastBeat.counter,
      title: lastBeat.title,
      subtitle: lastBeat.subtitle,
    });
    setLastBeat({
      beat: state.beat,
      counter: state.tourCounter,
      title: resolvedTitle,
      subtitle: resolvedSubtitle,
    });
  } else if (
    lastBeat.counter !== state.tourCounter ||
    lastBeat.title !== resolvedTitle ||
    lastBeat.subtitle !== resolvedSubtitle
  ) {
    setLastBeat({
      beat: state.beat,
      counter: state.tourCounter,
      title: resolvedTitle,
      subtitle: resolvedSubtitle,
    });
  }

  useEffect(() => {
    if (!prevCopy) return;
    const t = window.setTimeout(() => setPrevCopy(null), 320);
    return () => window.clearTimeout(t);
  }, [prevCopy]);

  const readyToContinue =
    !state.isCurrentBeatGated &&
    (state.beat === 2 || ((state.beat === 3 || state.beat === 4) && state.tourInteractiveComplete));

  return (
    <div
      className="imm-tour-top"
      onPointerDown={(e) => {
        if (e.button !== 0) return;
        const target = e.target as HTMLElement | null;
        if (target?.closest("button, input, a, .imm-theater-lights, .imm-tl-dock, .imm-tl-pill")) return;
        send("armTheaterDrag");
        if (readyToContinue && !target?.closest(".imm-top-chrome")) {
          send("nudgeContinue");
        }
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

export function TourBottomHUD({
  state,
  send,
  strings,
  completedShortcuts,
  onTriggerShortcut,
}: {
  state: ImmersivePayload;
  send: ImmersiveSendFn;
  strings: Strings;
  completedShortcuts: Set<string>;
  onTriggerShortcut: (id: string) => void;
}) {
  const [shaking, setShaking] = useState(false);
  const lastTokenRef = useRef(state.nudgeToken);
  const shakeRafRef = useRef<number | null>(null);
  const shakeTimerRef = useRef<number | null>(null);
  const shakeStopVisRef = useRef<(() => void) | null>(null);

  const cancelShake = useCallback(() => {
    if (shakeRafRef.current !== null) {
      window.cancelAnimationFrame(shakeRafRef.current);
      shakeRafRef.current = null;
    }
    if (shakeTimerRef.current !== null) {
      window.clearTimeout(shakeTimerRef.current);
      shakeTimerRef.current = null;
    }
    shakeStopVisRef.current?.();
    shakeStopVisRef.current = null;
  }, []);

  useEffect(() => {
    if (state.nudgeToken > lastTokenRef.current) {
      lastTokenRef.current = state.nudgeToken;
      cancelShake();
      setShaking(false);
      const doc = typeof document === "undefined" ? undefined : document;
      if (isPageHidden(doc)) return;
      if (doc && typeof doc.addEventListener === "function") {
        shakeStopVisRef.current = onPageVisibilityChange((hidden) => {
          if (hidden) {
            cancelShake();
            setShaking(false);
          }
        }, doc);
      }
      shakeRafRef.current = window.requestAnimationFrame(() => {
        shakeRafRef.current = null;
        if (isPageHidden(doc)) {
          cancelShake();
          setShaking(false);
          return;
        }
        setShaking(true);
        shakeTimerRef.current = window.setTimeout(() => {
          shakeTimerRef.current = null;
          shakeStopVisRef.current?.();
          shakeStopVisRef.current = null;
          setShaking(false);
        }, 400);
      });
      return cancelShake;
    }
    lastTokenRef.current = state.nudgeToken;
  }, [state.nudgeToken, cancelShake]);

  useEffect(() => cancelShake, [cancelShake]);

  const isGated = state.isCurrentBeatGated;
  const isFinalBeat = state.beat === 4;
  const showNextStyle = !isGated;
  const isNudged = Boolean(state.nudgeMessage) && isGated;
  const hideControls = state.beat === 1 || ((state.beat === 3 || state.beat === 4) && !state.tourInteractiveComplete);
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
        if (e.button !== 0) return;
        const target = e.target as HTMLElement | null;
        if (
          target?.closest(
            "button, input, a, .imm-tl-dock, .imm-tl-pill, .imm-step-dots, .imm-dots, .imm-keycap-pill, .imm-lang-btn",
          )
        ) {
          return;
        }
        send("armTheaterDrag");
        if (readyToContinue) {
          send("nudgeContinue");
        }
      }}
    >
      {!hideControls && (
        <div
          key={`ctrl-${state.beat}-${state.beat === 3 || state.beat === 4 ? state.tourInteractiveComplete : "on"}`}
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
        </div>
      )}

      <StepDots state={state} send={send} />
      <LanguageButton state={state} send={send} strings={strings} className="imm-lang-btn-tour" />
    </div>
  );
}
