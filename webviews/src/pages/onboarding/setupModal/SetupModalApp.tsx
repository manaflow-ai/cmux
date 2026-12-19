import { useCallback, useEffect, useState } from "react";
import { Button } from "../../../ui/Button";
import type { PageClient } from "../../shared/pageClient";
import browserPreview from "./assets/welcome-browser.png";
import chiefPreview from "./assets/welcome-chief.png";
import workStylePreview from "./assets/welcome-work.png";
import "../immersive/immersive.css";
import "../browserImport.css";
import {
  ImportStepPane,
  MakeItYoursStepPane,
  MobileQRStepPane,
  PermissionsStepPane,
  WorkStyleStepPane,
} from "./SetupModalSteps";
import { SETUP_STEPS, type SetupCallFn, type SetupModalPayload, type SetupModalStepId } from "./types";
import "./setupModal.css";

function StepCheckIcon() {
  return (
    <svg width="11" height="11" viewBox="0 0 14 14" fill="none" aria-hidden="true">
      <path
        d="M2.75 7.25L5.6 10.1L11.25 4.2"
        stroke="currentColor"
        strokeWidth="2"
        strokeLinecap="round"
        strokeLinejoin="round"
      />
    </svg>
  );
}

function CloseGlyph() {
  return (
    <svg width="11" height="11" viewBox="0 0 12 12" fill="none" aria-hidden="true">
      <path
        d="M2.25 2.25L9.75 9.75M9.75 2.25L2.25 9.75"
        stroke="currentColor"
        strokeWidth="1.5"
        strokeLinecap="round"
      />
    </svg>
  );
}

const highlights = [
  {
    image: workStylePreview,
    title: "Chat or Terminal",
    description: "Choose the default for new tabs and workspaces in Settings → General → Work style.",
  },
  {
    image: chiefPreview,
    title: "Meet Chief",
    description: "An assistant that remembers your projects and runs agents for you.",
  },
  {
    image: browserPreview,
    title: "Built-in browser",
    description: "Read docs or preview your local site in a split next to your code.",
  },
];

const CLASSIC_HOLD_MS = 600;

// Release before opening the native confirmation. A held Return key must not also confirm it.
function ClassicSwitchButton({ disabled, call }: { disabled: boolean; call: SetupCallFn }) {
  const [press, setPress] = useState<{ source: number | string; start: number } | null>(null);
  const cancel = () => setPress(null);
  const review = () => call("cmux.onboarding.setup.switchToClassic");

  useEffect(() => {
    if (disabled) setPress(null);
    const reset = () => setPress(null);
    window.addEventListener("blur", reset);
    return () => window.removeEventListener("blur", reset);
  }, [disabled]);

  const release = (source: number | string, end: number) => {
    if (source !== press?.source) return;
    cancel();
    if (!disabled && end - press.start >= CLASSIC_HOLD_MS) review();
  };

  return (
    <Button
      bare
      type="button"
      className="sm-classic-switch"
      disabled={disabled}
      aria-description="Hold for a moment, then release to review the switch. You can cancel before cmux quits."
      onPointerDown={(e) => {
        if (e.button === 0 && e.isPrimary && !e.ctrlKey) setPress({ source: e.pointerId, start: e.timeStamp });
      }}
      onPointerUp={(e) => {
        // Touch and pen can still send pointerup here after sliding outside the button.
        const rect = e.currentTarget.getBoundingClientRect();
        if (e.clientX < rect.left || e.clientX > rect.right || e.clientY < rect.top || e.clientY > rect.bottom) {
          cancel();
          return;
        }
        release(e.pointerId, e.timeStamp);
      }}
      onPointerLeave={cancel}
      onPointerCancel={cancel}
      onBlur={cancel}
      onKeyDown={(e) => {
        if (e.key !== "Enter" && e.key !== " ") return;
        e.preventDefault();
        e.stopPropagation();
        if (!e.repeat && !e.nativeEvent.isComposing && !e.metaKey && !e.ctrlKey && !e.altKey) {
          setPress({ source: e.key, start: e.timeStamp });
        }
      }}
      onKeyUp={(e) => {
        if (e.key !== "Enter" && e.key !== " ") return;
        e.preventDefault();
        release(e.key, e.timeStamp);
      }}
      onClick={(e) => {
        // VoiceOver and other assistive tools can activate a button without a physical press.
        if (e.detail === 0 && !press && !disabled) review();
      }}
    >
      <svg width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" aria-hidden="true">
        {press ? (
          <g transform="rotate(-90 8 8)" strokeWidth="2">
            <circle cx="8" cy="8" r="6" opacity="0.24" />
            <circle
              className="sm-hold-progress"
              cx="8"
              cy="8"
              r="6"
              pathLength="1"
              strokeDasharray="1 1"
              strokeLinecap="round"
              style={{ animationDuration: `${CLASSIC_HOLD_MS}ms` }}
            />
          </g>
        ) : (
          <path
            d="M5 2 1.75 5.25 5 8.5M2 5.25h7.5a4 4 0 0 1 0 8H7"
            strokeWidth="1.4"
            strokeLinecap="round"
            strokeLinejoin="round"
          />
        )}
      </svg>
      Hold to switch back to Classic
    </Button>
  );
}

function ClassicWelcome({ state, call }: { state: SetupModalPayload; call: SetupCallFn }) {
  const close = () => call("cmux.onboarding.setup.close");
  const restore = state.classicRestoreProgress;
  const restorePercent = restore ? Math.round(restore.fraction * 100) : 0;
  return (
    <div className="sm-scrim">
      <div className="sm-dialog sm-welcome" role="dialog" aria-modal="true" aria-labelledby="sm-welcome-title">
        <div className="sm-top-actions">
          <Button bare type="button" className="sm-close-btn" aria-label="Close setup" onClick={close}>
            <CloseGlyph />
          </Button>
        </div>
        <div className="sm-welcome-body">
          <header>
            <h1 id="sm-welcome-title">The new cmux</h1>
            <p>
              Chat with an agent right next to your terminal.
              {state.canSwitchToClassic && " You can switch back to cmux Classic anytime."}
            </p>
          </header>
          <div className="sm-highlights">
            {highlights.map(({ image, title, description }) => (
              <article key={title}>
                <img src={image} alt="" draggable={false} />
                <div>
                  <h2>{title}</h2>
                  <p>{description}</p>
                </div>
              </article>
            ))}
          </div>
          {restore && (
            <div className="sm-classic-restore" role="status" aria-live="polite">
              <div className="sm-classic-restore-heading">
                <strong>Restoring Classic workspaces</strong>
                <span>{restore.handled} of {restore.total} ({restorePercent}%)</span>
              </div>
              <div className="sm-classic-restore-track" aria-hidden="true">
                <div className="sm-classic-restore-fill" style={{ width: `${restorePercent}%` }} />
              </div>
              <p>You can dismiss this welcome while the restore continues.</p>
            </div>
          )}
        </div>
        {state.classicMessage && <p role="status">{state.classicMessage}</p>}
        <footer>
          {state.canSwitchToClassic && (
            <div className="sm-welcome-return">
              <ClassicSwitchButton disabled={state.switchingToClassic} call={call} />
            </div>
          )}
          <Button bare type="button" className="imm-quiet-link sm-welcome-skip" onClick={close}>
            Skip setup
          </Button>
          <Button
            bare
            type="button"
            className="imm-primary-full sm-primary-cta"
            disabled={state.switchingToClassic}
            onClick={() => call("cmux.onboarding.setup.begin")}
          >
            Set up cmux
          </Button>
        </footer>
      </div>
    </div>
  );
}

function EyeIcon() {
  return (
    <svg width="13" height="13" viewBox="0 0 16 16" fill="none" aria-hidden="true">
      <path
        d="M1.5 8C2.9 4.9 5.2 3.4 8 3.4C10.8 3.4 13.1 4.9 14.5 8C13.1 11.1 10.8 12.6 8 12.6C5.2 12.6 2.9 11.1 1.5 8Z"
        stroke="currentColor"
        strokeWidth="1.35"
        strokeLinejoin="round"
      />
      <circle cx="8" cy="8" r="2" stroke="currentColor" strokeWidth="1.35" />
    </svg>
  );
}

function primaryCtaLabel(state: SetupModalPayload): string {
  if (state.step === "importData") {
    const imp = state.importer;
    const selectedReady = imp.rows.filter(
      (r) => r.kind === "profile" && r.checked && !r.needsFullDiskAccess && r.state.kind === "idle",
    ).length;
    if (imp.phase === "importing") return "Importing...";
    if (selectedReady > 0 && !imp.summary) return "Import Selected";
    return "Continue";
  }
  if (state.step === "permissions") return "Done";
  return "Continue";
}

export function SetupModalApp({
  client,
  initial,
  onReady,
}: {
  client: PageClient;
  initial: SetupModalPayload;
  onReady?: () => void;
}) {
  const [state, setState] = useState<SetupModalPayload>(initial);
  const [optimisticStep, setOptimisticStep] = useState<SetupModalStepId | null>(null);

  useEffect(() => {
    if (!onReady) return;
    const previews = document.querySelectorAll<HTMLImageElement>(".sm-welcome .sm-highlights img");
    void Promise.allSettled(Array.from(previews, (image) => image.decode())).then(onReady);
  }, [onReady]);

  useEffect(() => {
    document.documentElement.classList.add("cmux-immersive");
    return () => {
      document.documentElement.classList.remove("cmux-immersive");
    };
  }, []);

  useEffect(() => {
    let active = true;
    const sub = client.subscribe("cmux.onboarding.changed", (event) => {
      if (!active || !event || typeof event !== "object") return;
      const next = event as SetupModalPayload;
      if (next.setupModal) {
        setState(next);
        setOptimisticStep(null);
      }
    });
    const onFocus = () => {
      void client.call("cmux.onboarding.focused", {}).catch(() => undefined);
    };
    window.addEventListener("focus", onFocus);
    return () => {
      active = false;
      window.removeEventListener("focus", onFocus);
      void sub.then((unsub) => unsub()).catch(() => undefined);
    };
  }, [client]);

  const call = useCallback(
    (op: string, params: Record<string, unknown> = {}) => {
      void client.call(op, params).catch(() => undefined);
    },
    [client],
  );

  const activeStepId = optimisticStep ?? state.step;
  const activeStepIdx = Math.max(
    0,
    SETUP_STEPS.findIndex((s) => s.id === activeStepId),
  );
  const currentMeta = SETUP_STEPS[activeStepIdx] ?? SETUP_STEPS[0];
  const completedSet = new Set(state.completedSteps);

  const handleSelectStep = (id: SetupModalStepId) => {
    if (id === activeStepId) return;
    setOptimisticStep(id);
    call("cmux.onboarding.setup.selectStep", { step: id });
  };

  useEffect(() => {
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.isComposing || e.repeat) return;
      if (e.key === "Escape") {
        e.preventDefault();
        if (state.isPeekingWorkspace) {
          call("cmux.onboarding.setup.togglePeek", { peeking: false });
        } else {
          call("cmux.onboarding.setup.close");
        }
        return;
      }
      if (e.key === "Enter" && !e.metaKey && !e.ctrlKey && !e.altKey) {
        const el = document.activeElement as HTMLElement | null;
        if (el?.tagName === "INPUT" || el?.tagName === "TEXTAREA" || el?.tagName === "BUTTON") return;
        e.preventDefault();
        call(state.upgradingClassic ? "cmux.onboarding.setup.begin" : "cmux.onboarding.setup.next");
      }
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [call, state.isPeekingWorkspace, state.upgradingClassic]);

  if (state.upgradingClassic) return <ClassicWelcome state={state} call={call} />;

  if (state.isPeekingWorkspace) {
    return (
      <div className="sm-peek-wrap">
        <div className="sm-peek-bar">
          <span className="sm-peek-label">Previewing workspace</span>
          <Button
            bare
            type="button"
            className="sm-peek-btn"
            onClick={() => call("cmux.onboarding.setup.togglePeek", { peeking: false })}
          >
            Back to setup
          </Button>
        </div>
      </div>
    );
  }

  const isInSubExplainer =
    activeStepId === "importData" &&
    (state.importer.phase === "explainingAccess" || state.importer.phase === "confirmingPasswords");
  const showBack = activeStepIdx > 0;
  const ctaLabel = primaryCtaLabel(state);
  const isImporting = activeStepId === "importData" && state.importer.phase === "importing";

  return (
    <div className="sm-scrim">
      <div className="sm-dialog" role="dialog" aria-modal="true" aria-labelledby="sm-step-title">
        <aside className="sm-rail" aria-label="Setup steps">
          <div className="sm-rail-header">
            <span className="sm-rail-brand">Set up cmux</span>
          </div>

          <nav className="sm-rail-list">
            {SETUP_STEPS.map((meta, idx) => {
              const isActive = meta.id === activeStepId;
              const isCompleted = completedSet.has(meta.id);
              return (
                <Button
                  bare
                  key={meta.id}
                  type="button"
                  className="sm-rail-item"
                  data-active={isActive}
                  data-done={isCompleted}
                  aria-current={isActive ? "step" : undefined}
                  onMouseDown={(e) => {
                    if (e.button === 0) handleSelectStep(meta.id);
                  }}
                  onClick={() => handleSelectStep(meta.id)}
                >
                  <span className="sm-rail-badge" data-active={isActive} data-done={isCompleted}>
                    {isCompleted ? <StepCheckIcon /> : idx + 1}
                  </span>
                  <span className="sm-rail-copy">
                    <span className="sm-rail-item-title">{meta.railTitle}</span>
                    <span className="sm-rail-item-sub">{meta.railSub}</span>
                  </span>
                </Button>
              );
            })}
          </nav>

          <div className="sm-rail-footer">
            <Button bare type="button" className="sm-skip-all" onClick={() => call("cmux.onboarding.setup.skipAll")}>
              Skip setup
            </Button>
          </div>
        </aside>

        <section className="sm-main" data-step={activeStepId}>
          <div className="sm-top-actions">
            {currentMeta.supportsPeek && (
              <Button
                bare
                type="button"
                className="imm-yours-collapse-btn sm-peek-pill"
                onClick={() => call("cmux.onboarding.setup.togglePeek", { peeking: true })}
              >
                <EyeIcon />
                <span>Peek</span>
              </Button>
            )}
            <Button
              bare
              type="button"
              className="sm-close-btn"
              aria-label="Close setup"
              onClick={() => call("cmux.onboarding.setup.close")}
            >
              <CloseGlyph />
            </Button>
          </div>

          <div className="sm-body" data-flush={activeStepId === "mobileQR"}>
            {activeStepId === "importData" && <ImportStepPane state={state} call={call} />}
            {activeStepId === "mobileQR" && <MobileQRStepPane state={state} />}
            {activeStepId === "permissions" && <PermissionsStepPane state={state} call={call} />}
            {activeStepId === "workStyle" && <WorkStyleStepPane state={state} call={call} />}
            {activeStepId === "makeItYours" && <MakeItYoursStepPane state={state} call={call} />}
          </div>

          {!isInSubExplainer && (
            <footer className="sm-footer">
              <div className="sm-footer-left">
                {showBack && (
                  <Button
                    bare
                    type="button"
                    className="imm-quiet-link"
                    onClick={() => call("cmux.onboarding.setup.back")}
                  >
                    Back
                  </Button>
                )}
              </div>

              <div className="sm-footer-right">
                <Button
                  bare
                  type="button"
                  className="imm-quiet-link"
                  onClick={() => call("cmux.onboarding.setup.skipStep")}
                >
                  Skip
                </Button>
                <Button
                  bare
                  type="button"
                  className="imm-primary-full sm-primary-cta"
                  disabled={isImporting}
                  onClick={() => call("cmux.onboarding.setup.next")}
                >
                  <span>{ctaLabel}</span>
                  {!isImporting && (
                    <span className="imm-enter-cap" aria-hidden="true">
                      ↵
                    </span>
                  )}
                </Button>
              </div>
            </footer>
          )}
        </section>
      </div>
    </div>
  );
}
