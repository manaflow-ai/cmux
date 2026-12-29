import {
  useCallback,
  useEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  type ComponentType,
  type CSSProperties,
} from "react";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { setAppLanguage } from "../../shared/appLanguage";
import type { Strings } from "../../shared/i18n";
import type { PageClient } from "../../shared/pageClient";
import type { ImmersivePayload } from "./ImmersiveOnboarding";
import { SplashBezelBounceStage } from "./SplashBezelBounceStage";
import { LanguageButton, LeftChrome, RightChrome, StepDots, TourBottomHUD, TourTopHUD } from "./ImmersiveStageChrome";
import { useIdleCtaShake } from "./immersiveStageShared";
import "./immersive.css";

type FullRootComponent = ComponentType<{
  client: PageClient;
  initial: ImmersivePayload;
  strings: Strings;
}>;

let fullRootPromise: Promise<FullRootComponent> | null = null;
let cachedFullRoot: FullRootComponent | null = null;

function preloadFullImmersiveRoot(): Promise<FullRootComponent> {
  if (cachedFullRoot) return Promise.resolve(cachedFullRoot);
  if (!fullRootPromise) {
    fullRootPromise = import("./ImmersiveOnboarding").then((mod) => {
      cachedFullRoot = mod.ImmersiveOnboardingRoot;
      return mod.ImmersiveOnboardingRoot;
    });
  }
  return fullRootPromise;
}

/**
 * Lightweight startup entry for Splash and Tour HUD surfaces.
 * Avoids pulling post-Splash stages, browser import, agent sign-in, icon catalogs,
 * and workflow PNGs into the initial WKWebView parse; preloads the full stage chunk
 * quietly in the background right after Splash settles.
 */
export function ImmersiveSplashEntry({
  client,
  initial,
  strings,
}: {
  client: PageClient;
  initial: ImmersivePayload;
  strings: Strings;
}) {
  const [state, setState] = useState<ImmersivePayload>(initial);
  const [splashIdle, setSplashIdle] = useState(false);
  const [FullRoot, setFullRoot] = useState<FullRootComponent | null>(() => cachedFullRoot);
  const [handedOff, setHandedOff] = useState(
    () => initial.surface === "overlay" && initial.stageIndex !== 0 && initial.stageIndex !== 1,
  );
  const [ctaHop, setCtaHop] = useState(false);
  const ctaHopTimerRef = useRef<number | null>(null);
  const ctaHopRafRef = useRef<number | null>(null);
  const lastCtaHopAtRef = useRef(0);
  const completedShortcutsSet = useMemo(() => new Set(state.completedShortcuts ?? []), [state.completedShortcuts]);
  const cancelCtaHop = useCallback(() => {
    if (ctaHopRafRef.current !== null) {
      window.cancelAnimationFrame(ctaHopRafRef.current);
      ctaHopRafRef.current = null;
    }
    if (ctaHopTimerRef.current !== null) {
      window.clearTimeout(ctaHopTimerRef.current);
      ctaHopTimerRef.current = null;
    }
  }, []);

  const needsFullStages =
    handedOff || (state.surface === "overlay" && state.stageIndex !== 0 && state.stageIndex !== 1);
  const needsFullStagesRef = useRef(needsFullStages);
  useLayoutEffect(() => {
    needsFullStagesRef.current = needsFullStages;
  }, [needsFullStages]);
  const ActiveFullRoot = FullRoot ?? cachedFullRoot;
  const showingFullRoot = needsFullStages && ActiveFullRoot !== null;

  useEffect(() => {
    if (needsFullStages && !handedOff) {
      setHandedOff(true);
    }
  }, [needsFullStages, handedOff]);

  useEffect(() => {
    if (showingFullRoot) return;
    document.documentElement.classList.add("cmux-immersive");
    let cancelled = false;
    let unsubscribe: (() => void) | null = null;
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
      if (!needsFullStagesRef.current) {
        document.documentElement.classList.remove("cmux-immersive");
      }
    };
  }, [client, showingFullRoot]);

  useEffect(() => {
    if (state.language === undefined) return;
    void setAppLanguage(state.language === "system" ? null : state.language);
  }, [state.language]);

  useEffect(() => {
    if (state.stageIndex !== 0) {
      setSplashIdle(false);
    }
  }, [state.stageIndex]);

  // Preload post-Splash stages quietly after Splash settles or once Tour starts (or immediately
  // when onboarding opens directly onto a later stage).
  const shouldPreloadFull = state.surface === "overlay" && (needsFullStages || splashIdle || state.stageIndex >= 1);
  useEffect(() => {
    if (ActiveFullRoot || !shouldPreloadFull) return;
    let cancelled = false;
    void preloadFullImmersiveRoot().then((Comp) => {
      if (!cancelled) setFullRoot(() => Comp);
    });
    return () => {
      cancelled = true;
    };
  }, [ActiveFullRoot, shouldPreloadFull]);

  useEffect(() => {
    const doc = typeof document === "undefined" ? undefined : document;
    const stopVisibility =
      doc && typeof doc.addEventListener === "function"
        ? onPageVisibilityChange((hidden) => {
            if (hidden) {
              cancelCtaHop();
              setCtaHop(false);
            }
          }, doc)
        : () => {};
    return () => {
      stopVisibility();
      cancelCtaHop();
    };
  }, [cancelCtaHop]);

  const overlayCtaReady =
    state.surface === "overlay" &&
    !state.handoffWait &&
    state.stageIndex === 0 &&
    splashIdle &&
    !state.isExpandingFromSplash;
  const overlayActivityKey = [state.stageIndex, state.splashReplayNonce, state.handoffWait ?? ""].join("|");
  const overlayIdleShake = useIdleCtaShake(overlayCtaReady, overlayActivityKey);

  const triggerOverlayCtaHop = () => {
    const doc = typeof document === "undefined" ? undefined : document;
    if (isPageHidden(doc)) return;
    const now = performance.now();
    if (now - lastCtaHopAtRef.current < 450) return;
    lastCtaHopAtRef.current = now;
    cancelCtaHop();
    setCtaHop(false);
    ctaHopRafRef.current = window.requestAnimationFrame(() => {
      ctaHopRafRef.current = null;
      if (isPageHidden(doc)) return;
      setCtaHop(true);
      ctaHopTimerRef.current = window.setTimeout(() => {
        setCtaHop(false);
        ctaHopTimerRef.current = null;
      }, 400);
    });
  };

  const send = (action: string, extra: Record<string, unknown> = {}) => {
    void client.call("cmux.onboarding.immersive", { action, ...extra }).catch(() => {});
  };
  const ask = (action: string, extra: Record<string, unknown> = {}): Promise<unknown> =>
    client.call("cmux.onboarding.immersive", { action, ...extra });

  if (state.surface === "tourTop") {
    return <TourTopHUD state={state} send={send} strings={strings} />;
  }
  if (state.surface === "tourBottom") {
    return (
      <TourBottomHUD
        state={state}
        send={send}
        strings={strings}
        completedShortcuts={completedShortcutsSet}
        onTriggerShortcut={(id) => {
          send("triggerShortcut", { id });
        }}
      />
    );
  }

  if (needsFullStages) {
    if (ActiveFullRoot) {
      return <ActiveFullRoot client={client} initial={state} strings={strings} />;
    }
    return null;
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
        if (e.button !== 0 || state.isExpandingFromSplash) return;
        const target = e.target as HTMLElement | null;
        if (
          target?.closest(
            "button, input, select, textarea, a, .imm-glass-card, .imm-theater-lights, .imm-step-dots, .imm-lang-btn",
          )
        ) {
          return;
        }
        send("armTheaterDrag");
        if (!target?.closest(".imm-top-chrome")) {
          triggerOverlayCtaHop();
        }
      }}
    >
      <div
        className="imm-top-chrome"
        data-fading={state.isExpandingFromSplash}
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
          ask={ask}
          strings={strings}
          dots={<StepDots state={state} send={send} />}
          onSplashIdleChange={setSplashIdle}
        />
      )}

      <LanguageButton
        state={state}
        send={send}
        strings={strings}
        className="imm-lang-btn-overlay"
        fading={state.isExpandingFromSplash}
        style={{
          right: state.safeInsets.right + 24,
          bottom: Math.max(18, state.safeInsets.bottom * 0.42),
        }}
      />
    </div>
  );
}
