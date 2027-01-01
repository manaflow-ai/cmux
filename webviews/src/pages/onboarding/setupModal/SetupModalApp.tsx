import { focusRoute } from "../../../ui/focusRoute";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { useCallback, useEffect, useLayoutEffect, useRef, useState, type CSSProperties } from "react";
import { Button } from "../../../ui/Button";
import { DENSITY_BODY_POINTS } from "../../../ui/textSize";
import type { Strings } from "../../shared/i18n";
import type { PageClient } from "../../shared/pageClient";
import browserPreview from "./assets/welcome-browser.png";
import chiefPreview from "./assets/welcome-chief.png";
import workStylePreview from "./assets/welcome-work.png";
import "../immersive/immersive.css";
import "../browserImport.css";
import { ImportStepPane, MobileQRStepPane, PermissionsStepPane, WorkStyleStepPane } from "./SetupModalSteps";
import { SETUP_STEPS, type SetupCallFn, type SetupModalPayload, type SetupModalStepId } from "./types";
import { type AppearanceEdit, MakeItYoursStepPane } from "./AppearanceStep";
import "./setupModal.css";
import "./appearance.css";

function CloseGlyph() {
  return (
    <svg width="14" height="14" viewBox="0 0 12 12" fill="none" aria-hidden="true">
      <path d="M2.5 2.5L9.5 9.5M9.5 2.5L2.5 9.5" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" />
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
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) reset();
    }, document);
    if (isPageHidden(document)) reset();
    return () => {
      window.removeEventListener("blur", reset);
      stopVisibility();
    };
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
        if (isPageHidden(e.currentTarget.ownerDocument)) return;
        if (e.button === 0 && e.isPrimary && !e.ctrlKey) setPress({ source: e.pointerId, start: e.timeStamp });
      }}
      onPointerUp={(e) => {
        if (isPageHidden(e.currentTarget.ownerDocument)) {
          cancel();
          return;
        }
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
  const restoreDone = restore?.restored === true;
  const classicMessage = [restore?.notice, state.classicMessage].filter(Boolean).join(" ");
  const restorePercent = restoreDone ? 100 : Math.min(99, Math.max(0, Math.round((restore?.fraction ?? 0) * 100)));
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
        </div>
        {restore && !restore.notice && (
          <div className="sm-classic-restore" role="status" aria-live="polite">
            <div className="sm-classic-restore-heading">
              <strong>{restoreDone ? "Classic workspaces restored" : "Restoring Classic workspaces"}</strong>
              <span>
                {restore.handled} of {restore.total} ({restorePercent}%)
              </span>
            </div>
            <div className="sm-classic-restore-track" aria-hidden="true">
              <div className="sm-classic-restore-fill" style={{ width: `${restorePercent}%` }} />
            </div>
            {!restoreDone && (
              <p className="sm-classic-restore-note">You can dismiss this welcome while the restore continues.</p>
            )}
          </div>
        )}
        {classicMessage && <p role="status">{classicMessage}</p>}
        <footer>
          {state.canSwitchToClassic && (
            <div className="sm-welcome-return">
              <ClassicSwitchButton disabled={state.switchingToClassic} call={call} />
            </div>
          )}
          <Button
            bare
            type="button"
            className="imm-primary-full sm-primary-cta"
            disabled={state.switchingToClassic}
            onClick={close}
          >
            Continue
          </Button>
        </footer>
      </div>
    </div>
  );
}

function primaryCtaLabel(step: SetupModalStepId, imp: SetupModalPayload["importer"]): string {
  if (step === "importData") {
    const selectedReady = imp.rows.filter(
      (r) => r.kind === "profile" && r.checked && !r.needsFullDiskAccess && r.state.kind === "idle",
    ).length;
    if (imp.phase === "importing") return "Importing...";
    if (selectedReady > 0 && !imp.summary) return "Import Selected";
    return "Continue";
  }
  if (step === "permissions") return "Done";
  return "Continue";
}

type PendingEdit = AppearanceEdit & { opid: string };
type AppearanceValues = Pick<SetupModalPayload, "chromeStyle" | "textSize" | "appearanceOpID"> & {
  density: string;
} & Partial<Pick<SetupModalPayload["makeItYours"], "background" | "material">>;

// A single snapshot may cover several clicks. Retire only the edits through
// the last one applied by the host, even for a sequence like Flat, Shell, Flat.
function unconfirmed(edits: PendingEdit[], values: AppearanceValues) {
  if (!edits.length) return edits;
  if (values.appearanceOpID) {
    const index = edits.findIndex((edit) => edit.opid === values.appearanceOpID);
    return index < 0 ? edits : edits.slice(index + 1);
  }
  // Older hosts send full snapshots with no operation ID.
  const confirmed = { chromeStyle: -1, density: -1, textSize: -1, background: -1, material: -1 };
  edits.forEach(({ field, value }, index) => {
    if (value === values[field]) confirmed[field] = index;
  });
  return edits.filter(({ field }, index) => index > confirmed[field]);
}

function previewAppearance(
  state: SetupModalPayload,
  edits: AppearanceEdit[],
  opened: SetupModalPayload["makeItYours"],
) {
  if (!edits.length) return state;
  const preview = { ...state, makeItYours: { ...state.makeItYours } };
  for (const edit of edits) {
    if (edit.field === "density") preview.makeItYours.density = edit.value;
    else if (edit.field === "chromeStyle") preview.chromeStyle = edit.value;
    else if (edit.field === "background") {
      preview.makeItYours.background = edit.value;
      // Match the native reset even if the next click beats its reply.
      if (edit.value === null) preview.makeItYours.material = opened.background === null ? opened.material : null;
    } else if (edit.field === "material") preview.makeItYours.material = edit.value;
    else preview.textSize = edit.value;
  }
  return preview;
}

// Granting access moves an app from "awaiting" to one or more profiles in
// the host response. Keep its original position in both the list and header.
function keepBrowserOrder(current: SetupModalPayload, next: SetupModalPayload): SetupModalPayload {
  const previous = current.importer.rows;
  if (!previous.length || !next.importer.rows.length) return next;
  const order = new Map(previous.map((row, index) => [row.browserName, index]));
  const rows = [...next.importer.rows].sort(
    (a, b) => (order.get(a.browserName) ?? previous.length) - (order.get(b.browserName) ?? previous.length),
  );
  return { ...next, importer: { ...next.importer, rows } };
}

export function SetupModalApp({
  client,
  initial,
  strings,
  onReady,
}: {
  client: PageClient;
  initial: SetupModalPayload;
  strings: Strings;
  onReady?: () => void;
}) {
  const [state, setState] = useState<SetupModalPayload>(initial);
  // Classic reads the user's settings only after the welcome screen.
  const [opened, setOpened] = useState(initial.upgradingClassic ? null : initial.makeItYours);
  const [edits, setEdits] = useState<PendingEdit[]>([]);
  const [optimisticStep, setOptimisticStep] = useState<{ id: SetupModalStepId } | null>(null);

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
    const sub = client.subscribe<SetupModalPayload | { setupAppearance: AppearanceValues }>(
      "cmux.onboarding.changed",
      (event) => {
        if (!active || !event || typeof event !== "object") return;
        if ("setupAppearance" in event) {
          const { chromeStyle, density, textSize, background, material } = event.setupAppearance;
          setState((current) => ({
            ...current,
            chromeStyle,
            textSize,
            makeItYours: {
              ...current.makeItYours,
              density,
              ...(background !== undefined && { background }),
              ...(material !== undefined && { material }),
            },
          }));
          setEdits((pending) => unconfirmed(pending, event.setupAppearance));
        } else if (event.setupModal) {
          if (!event.upgradingClassic) setOpened((current) => current ?? event.makeItYours);
          setState((current) => keepBrowserOrder(current, event));
          setEdits((pending) =>
            unconfirmed(pending, {
              appearanceOpID: event.appearanceOpID,
              chromeStyle: event.chromeStyle,
              density: event.makeItYours.density,
              background: event.makeItYours.background,
              material: event.makeItYours.material,
              textSize: event.textSize ?? null,
            }),
          );
          setOptimisticStep(null);
        }
      },
      { setupAppearance: true, setupBackdrop: true },
    );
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

  const editAppearance = (change: AppearanceEdit) => {
    const op = `cmux.onboarding.makeItYours.${change.field}`;
    const params = change.field === "background" ? { id: change.value } : { value: change.value };
    // Older tagged apps echo the last size or style ID on picture changes.
    // Their complete snapshots remain authoritative for these two fields.
    if (!initial.tracksBackdropEdits && (change.field === "background" || change.field === "material")) {
      call(op, params);
      return;
    }
    const edit = { ...change, opid: crypto.getRandomValues(new Uint32Array(4)).join("-") };
    setEdits((pending) => [...pending, edit]);
    // Send every write during its original user gesture. A rejected write
    // rolls back only its own change, even if a later click has the same value.
    void client.call(op, params, { opid: edit.opid }).catch(() => {
      setEdits((pending) => pending.filter((item) => item !== edit));
    });
  };

  const activeStepId = optimisticStep?.id ?? state.step;
  const activeStepIdx = Math.max(
    0,
    SETUP_STEPS.findIndex((s) => s.id === activeStepId),
  );
  const currentMeta = SETUP_STEPS[activeStepIdx] ?? SETUP_STEPS[0];
  const detectingBrowsers =
    activeStepId === "importData" && (state.importer.phase === "idle" || state.importer.phase === "detecting");
  const isImporting = activeStepId === "importData" && state.importer.phase === "importing";
  const confirmingPasswords = activeStepId === "importData" && state.importer.phase === "confirmingPasswords";
  const primaryDisabled = detectingBrowsers || isImporting;

  const dialog = useRef<HTMLDivElement>(null);
  useLayoutEffect(() => {
    // The rail and Back survive step changes. Return must not reactivate
    // the control from the previous step.
    if (document.activeElement?.matches(".sm-rail-item:not([aria-current]), .sm-footer-left button")) {
      focusRoute(dialog.current, "person", "change setup step", { preventScroll: true });
    }
  }, [activeStepId]);

  const handleSelectStep = (id: SetupModalStepId) => {
    if (id === activeStepId) return;
    const request = { id };
    setOptimisticStep(request);
    void client.call("cmux.onboarding.setup.selectStep", { step: id }).catch(() => {
      // Return to the host's step only if this exact click is still pending.
      // A newer click can target the same step, and a host update can supersede both.
      setOptimisticStep((pending) => (pending === request ? null : pending));
    });
  };

  useEffect(() => {
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.isComposing || e.keyCode === 229 || e.defaultPrevented) return;
      if (e.key === "Escape") {
        if (e.repeat || e.metaKey || e.ctrlKey || e.altKey || e.shiftKey) return;
        e.preventDefault();
        if (state.isPeekingWorkspace) {
          call("cmux.onboarding.setup.togglePeek", { peeking: false });
        } else {
          call("cmux.onboarding.setup.close");
        }
        return;
      }
      if (e.key === "Enter" && !e.metaKey && !e.ctrlKey && !e.altKey && !e.shiftKey) {
        if (confirmingPasswords || state.switchingToClassic) return;
        // Return accepts the current choice. Keep keyboard activation on other
        // actions, including a different rail step, Back and permission buttons.
        const el = document.activeElement;
        const acceptsReturn = el?.matches(
          '.sm-primary-cta, [aria-current="step"], .sm-wf-card[aria-pressed="true"], input[type="radio"], input[type="checkbox"], input[type="range"]',
        );
        if (
          !acceptsReturn &&
          el?.closest(
            'input, textarea, select, button, a[href], [contenteditable]:not([contenteditable="false"]), [role="menu"], [role="listbox"], [role="dialog"]:not(.sm-dialog), [role="alertdialog"], .ui-popup',
          )
        )
          return;
        e.preventDefault();
        if (e.repeat || primaryDisabled) return;
        if (state.isPeekingWorkspace) {
          call("cmux.onboarding.setup.togglePeek", { peeking: false });
          return;
        }
        call(state.upgradingClassic ? "cmux.onboarding.setup.close" : "cmux.onboarding.setup.next");
      }
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [
    call,
    confirmingPasswords,
    primaryDisabled,
    state.isPeekingWorkspace,
    state.switchingToClassic,
    state.upgradingClassic,
  ]);

  if (state.upgradingClassic) return <ClassicWelcome state={state} call={call} />;

  // The host page scale floors smaller sizes at Default. Preview the same
  // whole-point body size as the rail, including unacknowledged edits.
  const preview = previewAppearance(state, edits, opened ?? state.makeItYours);
  const body = DENSITY_BODY_POINTS[preview.makeItYours.density] ?? DENSITY_BODY_POINTS.cozy;
  const points = preview.textSize ?? Math.round(body);
  const typeStyle = { "--text-body": `${points}px` } as CSSProperties;

  if (state.isPeekingWorkspace) {
    return (
      <div className="sm-peek-wrap" style={typeStyle}>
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

  const showBack = activeStepIdx > 0;
  const ctaLabel = primaryCtaLabel(activeStepId, state.importer);

  return (
    <div className="sm-scrim" style={typeStyle}>
      <div
        ref={dialog}
        tabIndex={-1}
        className="sm-dialog"
        role="dialog"
        aria-modal="true"
        aria-labelledby="sm-step-title"
      >
        <aside className="sm-rail" aria-label="Setup steps">
          <div className="sm-rail-header">
            <span className="sm-rail-brand">Set up cmux</span>
          </div>

          <nav className="sm-rail-list">
            {SETUP_STEPS.map((meta, idx) => {
              const isActive = meta.id === activeStepId;
              return (
                <Button
                  bare
                  key={meta.id}
                  type="button"
                  className="sm-rail-item"
                  data-active={isActive}
                  aria-current={isActive ? "step" : undefined}
                  onClick={() => handleSelectStep(meta.id)}
                >
                  <span className="sm-rail-badge" data-active={isActive}>
                    {idx + 1}
                  </span>
                  <span className="sm-rail-copy">
                    <span className="sm-rail-item-title">
                      {meta.id === "makeItYours" ? strings.t("onboarding.setup.appearance.title") : meta.railTitle}
                    </span>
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

          <div key={activeStepId} className="sm-body" data-flush={activeStepId === "mobileQR"}>
            {activeStepId === "importData" && (
              <ImportStepPane strings={strings} state={state} call={call} detecting={detectingBrowsers} />
            )}
            {activeStepId === "mobileQR" && <MobileQRStepPane state={state} />}
            {activeStepId === "permissions" && <PermissionsStepPane state={state} call={call} />}
            {activeStepId === "workStyle" && <WorkStyleStepPane strings={strings} state={state} call={call} />}
            {activeStepId === "makeItYours" && (
              <MakeItYoursStepPane strings={strings} state={preview} edit={editAppearance} />
            )}
          </div>

          {!confirmingPasswords && (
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
                {currentMeta.supportsPeek && (
                  <Button
                    bare
                    type="button"
                    className="imm-quiet-link sm-preview-btn"
                    onClick={() => call("cmux.onboarding.setup.togglePeek", { peeking: true })}
                  >
                    {strings.t("onboarding.imm.yours.preview")}
                  </Button>
                )}
                <Button
                  bare
                  type="button"
                  className="imm-primary-full sm-primary-cta"
                  disabled={primaryDisabled}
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
