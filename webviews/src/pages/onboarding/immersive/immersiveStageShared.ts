import { useEffect, useState } from "react";
import { prefersReducedMotion } from "../../../ui/mediaQuery";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import type { ImmersivePayload } from "./ImmersiveOnboarding";

// What the stage chrome shares with the stages. It is a module of its own so the chrome file exports components only.

const DEFAULT_ACTIVE_STAGES: ReadonlyArray<{ stageIndex: number; label: string }> = [
  { stageIndex: 0, label: "Splash" },
  { stageIndex: 1, label: "Live Tour" },
  { stageIndex: 3, label: "Permissions" },
  { stageIndex: 4, label: "Import" },
  { stageIndex: 5, label: "Make Yours" },
  { stageIndex: 6, label: "Card" },
];

export function resolveActiveStages(state: ImmersivePayload): ReadonlyArray<{ stageIndex: number; label: string }> {
  if (state.activeStages && state.activeStages.length > 0) {
    let needsFilter = false;
    for (let i = 0; i < state.activeStages.length; i += 1) {
      const step = state.activeStages[i]!;
      if (step.stageIndex === 8 || step.label === "Plans") {
        needsFilter = true;
        break;
      }
    }
    if (!needsFilter) return state.activeStages;
    const out: Array<{ stageIndex: number; label: string }> = [];
    for (let i = 0; i < state.activeStages.length; i += 1) {
      const step = state.activeStages[i]!;
      if (step.stageIndex !== 8 && step.label !== "Plans") out.push(step);
    }
    return out;
  }
  if (!state.featureFlags) return DEFAULT_ACTIVE_STAGES;
  const stages: Array<{ stageIndex: number; label: string }> = [
    { stageIndex: 0, label: "Splash" },
    { stageIndex: 1, label: "Live Tour" },
    { stageIndex: 3, label: "Permissions" },
  ];
  if (state.featureFlags.mobileQR) stages.push({ stageIndex: 7, label: "iPhone" });
  stages.push({ stageIndex: 4, label: "Import" });
  stages.push({ stageIndex: 5, label: "Make Yours" });
  stages.push({ stageIndex: 6, label: "Card" });
  return stages;
}

const IDLE_CTA_SHAKE_MS = 5000;
const IDLE_CTA_SHAKE_DUR_MS = 400;

export function useIdleCtaShake(enabled: boolean, activityKey: string): boolean {
  const [idleShaking, setIdleShaking] = useState(false);
  if (!enabled && idleShaking) setIdleShaking(false);

  useEffect(() => {
    if (!enabled) return;
    const reduced = typeof window !== "undefined" && prefersReducedMotion(window);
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

    const doc = typeof document === "undefined" ? undefined : document;
    const scheduleNext = () => {
      if (isPageHidden(doc)) return;
      if (waitTimer !== null) window.clearTimeout(waitTimer);
      waitTimer = window.setTimeout(() => {
        waitTimer = null;
        if (isPageHidden(doc)) return;
        setIdleShaking(false);
        rafId = window.requestAnimationFrame(() => {
          rafId = 0;
          if (isPageHidden(doc)) return;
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
      if (!isPageHidden(doc)) scheduleNext();
    };

    const stopVisibility =
      doc && typeof doc.addEventListener === "function"
        ? onPageVisibilityChange((hidden) => {
            if (hidden) {
              clearTimers();
              setIdleShaking(false);
            } else {
              scheduleNext();
            }
          }, doc)
        : () => {};

    if (!isPageHidden(doc)) scheduleNext();
    window.addEventListener("pointerdown", onActivity, true);
    window.addEventListener("keydown", onActivity, true);
    window.addEventListener("wheel", onActivity, { capture: true, passive: true });
    window.addEventListener("input", onActivity, true);
    window.addEventListener("change", onActivity, true);

    return () => {
      stopVisibility();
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
