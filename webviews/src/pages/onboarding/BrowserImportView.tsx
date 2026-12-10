// Shared modern browser-import view used by both ImmersiveOnboarding (Stage 5) and the Command
// Palette standalone "Import from browser" window (ImportStep).
// All interactive handlers invoke callbacks synchronously inside DOM click / change events so
// OnboardingPageProvider's strict per-click macOS user-gesture verification is preserved.
import type { CSSProperties, MouseEvent, ReactNode } from "react";
import { Button } from "../../ui/Button";
import { Select } from "../../ui/Select";
import { Tooltip } from "../../ui/Tooltip";
import { Lock, Spinner } from "../../agent-session/acpmux/conversation/icons";
import {
  fanSlot,
  useDarkTemplateIcons,
  type BrowserImportIcon,
  type BrowserImportRow,
  type BrowserImportState,
} from "./browserImportModel";
import "./browserImport.css";

/** The target menu's value for a row's own new matching profile. */
const NEW_PROFILE = "";

/** Empty row list sentinel so `useDarkTemplateIcons` gets a stable reference when pre-probed. */
const EMPTY_ROWS: readonly BrowserImportRow[] = [];

/** Controls inside a profile row that handle their own clicks without toggling the row. */
const ROW_CONTROLS =
  "input, button, select, a, label, [role='button'], [role='checkbox'], [role='combobox'], [role='menu'], [role='listbox'], .bi-row-target, .onb-import-target";

export interface BrowserImportLabels {
  title: string;
  subtitle: string;
  notSearched: string;
  checking: string;
  emptyTitle: string;
  emptyDetail: string;
  folderAccessNeeded: string;
  allowAccess: string;
  needsFullDiskAccess: string;
  openSystemSettings: string;
  defaultProfile: string;
  done: string;
  importing: string;
  waiting: string;
  failed: string;
  keepInSyncTitle: string;
  keepInSyncDetail: string;
  accessTitle: (browserName: string) => string;
  accessNone?: string;
  accessHow: (browserName: string) => string;
  accessStep1?: string;
  accessStep2?: string;
  accessNotGranted: (folder: string) => string;
  consentTitle: string;
  consentLine: (keychainItems: readonly string[], includesFirefox: boolean) => string;
  consentDenied: string;
  skipPasswords: string;
  passwordsCSV: string;
  kindLabel: (kind: string) => string;
  rowDetail: (
    row: BrowserImportRow,
    needsFDA: boolean,
  ) => {
    text: string;
    tooltip: string | null;
    /** Whether a completed row has data to show as a successful import. */
    ok?: boolean;
  };
  summaryLine: () => string;
  /** Optional warning state for completed summaries (for example skipped passwords). */
  summaryWarns?: () => boolean;
  targetLabel?: string;
  targetNew?: string;
  importProfileLabel?: (browserName: string, profileName?: string | null) => string;
  importFromBrowserAria: (browserName: string, profileName?: string | null) => string;
  dataGroupAria: string;
}

export interface BrowserImportHandlers {
  onToggleProfile: (id: string) => void;
  onToggleKind: (kind: string) => void;
  onToggleKeepInSync: () => void;
  onAskAccess: (browser: string) => void;
  onOpenFullDiskAccess: () => void;
  onSkipPasswords: () => void;
  onPasswordsCSV: () => void;
  onSetTarget?: (id: string, target: string | null) => void;
}

export interface BrowserImportViewProps {
  importer: BrowserImportState | null | undefined;
  /** Optional pre-filtered rows (ImmersiveOnboarding filters out non-browser Electron apps). */
  rows?: readonly BrowserImportRow[];
  variant: "immersive" | "standalone";
  labels: BrowserImportLabels;
  handlers: BrowserImportHandlers;
  /** Fallback icon shown when no colorful browser icon is detected (e.g. cmux mark in immersive). */
  fallbackIcon?: string;
  /** Progress bar fraction (0..1) rendered over explainers in standalone mode. */
  explainerProgress?: number | null;
  /** Render per-row cmux target profile selector when multiple target profiles exist. */
  showTargets?: boolean;
  /** Offline notice line shown under the header in standalone mode. */
  offlineLine?: string | null;
  /** Pre-probed dark template icon URLs (immersive pre-warms them before Stage 5 mounts). */
  darkTemplateSrcs?: ReadonlySet<string>;
  /** Optional card rendered above the browser list (e.g. cmux Classic import in immersive onboarding). */
  beforeList?: ReactNode;
  /** Hide the browser list when empty (used when `beforeList` carries the primary card). */
  hideEmptyList?: boolean;
  /** Optional footer/CTA actions slot (used by ImmersiveOnboarding inside its glass card). */
  actions?: ReactNode;
}

function CheckMark({ size }: { size: number }) {
  return (
    <svg
      width={size}
      height={size}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth="2.4"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
    >
      <path d="M3.5 8.4L6.6 11.5L12.6 4.8" />
    </svg>
  );
}

function GlobeIcon() {
  return (
    <svg
      width="20"
      height="20"
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.6"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
    >
      <circle cx="12" cy="12" r="9" />
      <path d="M3.6 9h16.8M3.6 15h16.8M12 3a13 13 0 0 0 0 18M12 3a13 13 0 0 1 0 18" />
    </svg>
  );
}

export function ImportProgressBar({ value }: { value: number | null }) {
  const fraction = Math.max(0, Math.min(1, value ?? 0));
  return (
    <div className="onb-progress" aria-hidden="true">
      <span className="onb-progress-bar" style={{ transform: `scaleX(${fraction})` }} />
    </div>
  );
}

export function BrowserImportView({
  importer,
  rows: rowsOverride,
  variant,
  labels,
  handlers,
  fallbackIcon,
  explainerProgress,
  showTargets = false,
  offlineLine,
  darkTemplateSrcs: externalDarkSrcs,
  beforeList,
  hideEmptyList = false,
  actions,
}: BrowserImportViewProps) {
  const phase = importer?.phase ?? "detecting";
  const rows = rowsOverride ?? importer?.rows ?? [];
  const probedDarkSrcs = useDarkTemplateIcons(externalDarkSrcs ? EMPTY_ROWS : rows);
  const darkTemplateSrcs = externalDarkSrcs ?? probedDarkSrcs;

  const editable = importer?.editable ?? false;
  const kinds = importer?.kinds ?? [];
  const kindChoices = importer?.kindChoices ?? [];
  const historySelected = kinds.includes("history");
  const isFinished = phase === "finished";
  const isDetecting = phase === "detecting";
  const isIdle = phase === "idle";
  const access = phase === "explainingAccess" ? (importer?.access ?? null) : null;
  const consent = phase === "confirmingPasswords" ? (importer?.consent ?? null) : null;
  const mode = consent != null ? "consent" : access != null ? "access" : "list";

  const isTemplateIcon = (icon?: BrowserImportIcon | null) =>
    Boolean(icon && (icon.template || darkTemplateSrcs.has(icon.src)));

  const uniqueBrowserIcons: Array<{ name: string; src: string }> = [];
  const seenBrowsers = new Set<string>();
  for (const row of rows) {
    if (row.icon?.src && !isTemplateIcon(row.icon) && !seenBrowsers.has(row.browserName)) {
      seenBrowsers.add(row.browserName);
      uniqueBrowserIcons.push({ name: row.browserName, src: row.icon.src });
    }
  }
  const heroBrowserIcons = uniqueBrowserIcons.slice(0, 4);

  const renderBrowserIcon = (icon?: BrowserImportIcon | null) => {
    if (!icon?.src) {
      return <span className="bi-browser-icon bi-icon-ph" aria-hidden="true" />;
    }
    if (isTemplateIcon(icon)) {
      return (
        <span className="bi-browser-icon bi-icon-template-wrap" aria-hidden="true">
          <span
            className="bi-icon-template"
            style={{
              WebkitMaskImage: `url("${icon.src}")`,
              maskImage: `url("${icon.src}")`,
            }}
          />
        </span>
      );
    }
    return <img className="bi-browser-icon" src={icon.src} alt="" draggable={false} />;
  };

  const summaryText = isFinished ? labels.summaryLine() : "";
  const offersTargets =
    showTargets && !importer?.targetFixed && (importer?.targetChoices.length ?? 0) > 0 && handlers.onSetTarget != null;

  return (
    <div className="bi-root" data-variant={variant} data-mode={mode} data-phase={phase}>
      <header className="bi-header">
        {heroBrowserIcons.length > 0 ? (
          <div className="bi-icon-stack" aria-hidden="true">
            {heroBrowserIcons.map((browser, i) => {
              const slot = fanSlot(i, heroBrowserIcons.length);
              return (
                <img
                  key={browser.name}
                  className="bi-stack-icon"
                  src={browser.src}
                  alt=""
                  draggable={false}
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
        ) : isDetecting && variant === "standalone" ? (
          <div className="bi-icon-stack" aria-hidden="true">
            {[0, 1, 2].map((i) => {
              const slot = fanSlot(i, 3);
              return (
                <span
                  key={i}
                  className="bi-stack-icon bi-stack-placeholder"
                  data-empty=""
                  style={
                    {
                      "--fan-x": `${slot.x}px`,
                      "--fan-y": `${slot.y}px`,
                      "--fan-rot": `${slot.rot}deg`,
                      "--fan-scale": slot.scale,
                      zIndex: slot.z,
                    } as CSSProperties
                  }
                />
              );
            })}
          </div>
        ) : fallbackIcon ? (
          <img className="bi-fallback-icon" src={fallbackIcon} alt="cmux" draggable={false} />
        ) : (
          <span className="bi-fallback-badge" aria-hidden="true">
            <GlobeIcon />
          </span>
        )}
        <h1 className={variant === "immersive" ? "bi-title imm-card-title" : "bi-title"}>{labels.title}</h1>
        <p className="bi-sub">{labels.subtitle}</p>
        {offlineLine && (
          <output className="onb-offline" aria-live="polite">
            {offlineLine}
          </output>
        )}
      </header>

      {access ? (
        <div className="bi-explainer" data-explainer="access">
          {explainerProgress != null && <ImportProgressBar value={explainerProgress} />}
          <h2 className="bi-explainer-title">{labels.accessTitle(access.browserName)}</h2>
          {labels.accessNone && <p className="bi-explainer-copy">{labels.accessNone}</p>}
          <p className="bi-explainer-copy">{labels.accessHow(access.browserName)}</p>
          {(labels.accessStep1 || labels.accessStep2) && (
            <div className="bi-explainer-steps">
              {labels.accessStep1 && <p className="bi-explainer-copy">{labels.accessStep1}</p>}
              {labels.accessStep2 && <p className="bi-explainer-copy">{labels.accessStep2}</p>}
            </div>
          )}
          <div className="bi-folder selectable">{access.folder}</div>
          {access.notGranted && (
            <output className="bi-note" aria-live="polite">
              {labels.accessNotGranted(access.folder)}
            </output>
          )}
        </div>
      ) : consent ? (
        <div className="bi-explainer" data-explainer="consent">
          {explainerProgress != null && <ImportProgressBar value={explainerProgress} />}
          <h2 className="bi-explainer-title bi-explainer-heading">
            <Lock size={16} className="bi-explainer-lock" />
            {labels.consentTitle}
          </h2>
          <p className="bi-explainer-copy">{labels.consentLine(consent.keychainItems, consent.includesFirefox)}</p>
          {consent.denied && (
            <output className="bi-note" aria-live="polite">
              {labels.consentDenied}
            </output>
          )}
          <div className="bi-explainer-links">
            <Button bare className="bi-quiet-link" disabled={consent.authorizing} onClick={handlers.onSkipPasswords}>
              {labels.skipPasswords}
            </Button>
            {importer?.offersPasswordCSV && (
              <Button bare className="bi-quiet-link" onClick={handlers.onPasswordsCSV}>
                {labels.passwordsCSV}
              </Button>
            )}
          </div>
        </div>
      ) : (
        <div className="bi-main">
          {beforeList}
          {!hideEmptyList && (
            <div className="bi-list" data-phase={phase} data-empty={rows.length === 0 ? "" : undefined}>
              {isIdle && rows.length === 0 ? (
                <div className="bi-row bi-row-empty">
                  <span className="bi-row-detail">{labels.notSearched}</span>
                </div>
              ) : isDetecting && rows.length === 0 ? (
                <div className="bi-row bi-row-checking">
                  <Spinner size={14} loading />
                  <span className="bi-row-detail">{labels.checking}</span>
                </div>
              ) : rows.length === 0 ? (
                <div className="bi-row bi-row-empty">
                  <span className="bi-row-title">{labels.emptyTitle}</span>
                  {labels.emptyDetail && <span className="bi-row-detail">{labels.emptyDetail}</span>}
                </div>
              ) : (
                rows.slice(0, 64).map((row) => {
                  if (row.kind === "awaiting") {
                    const browserKey = row.browser ?? row.browserName;
                    return (
                      <div
                        key={`awaiting:${browserKey}`}
                        className="bi-row"
                        data-row={`awaiting:${browserKey}`}
                        data-state="awaiting"
                      >
                        <div className="bi-row-left">
                          <span className="bi-icon-wrap">{renderBrowserIcon(row.icon)}</span>
                          <div className="bi-row-copy">
                            <div className="bi-row-title">{row.browserName}</div>
                            <div className="bi-row-detail">{labels.folderAccessNeeded}</div>
                          </div>
                        </div>
                        <div className="bi-row-trailing">
                          <Button
                            bare
                            className="bi-capsule-btn"
                            onClick={() => {
                              if (row.browser) handlers.onAskAccess(row.browser);
                            }}
                          >
                            {labels.allowAccess}
                          </Button>
                        </div>
                      </div>
                    );
                  }

                  const rowState = row.state?.kind ?? "idle";
                  const needsFDA = Boolean(row.needsFullDiskAccess) && rowState === "idle";
                  const checked = Boolean(row.checked);
                  const rowInteractive = editable && !needsFDA && rowState === "idle";
                  const showsTarget = offersTargets && rowInteractive && checked;
                  const detail = labels.rowDetail(row, needsFDA);
                  const rowTitle =
                    labels.importProfileLabel?.(row.browserName, row.profileName) ?? row.browserName;
                  const rowOk = rowState === "done" && detail.ok !== false;
                  const onRowClick = (event: MouseEvent<HTMLDivElement>) => {
                    if ((event.target as Element).closest(ROW_CONTROLS)) return;
                    if (needsFDA) handlers.onOpenFullDiskAccess();
                    else if (rowInteractive && row.id) handlers.onToggleProfile(row.id);
                  };

                  return (
                    <div
                      key={row.id ?? row.browserName}
                      className="bi-row bi-profile-row"
                      role="presentation"
                      data-row={row.id ?? row.browserName}
                      data-state={rowState}
                      data-checked={checked}
                      data-interactive={rowInteractive}
                      data-access={needsFDA || undefined}
                      onClick={onRowClick}
                    >
                      <div className="bi-row-left">
                        <span className="bi-icon-wrap">
                          {renderBrowserIcon(row.icon)}
                          {row.avatar?.src && (
                            <img className="bi-avatar" src={row.avatar.src} alt="" draggable={false} />
                          )}
                        </span>
                        <div className="bi-row-copy">
                          <div className="bi-row-title">{rowTitle}</div>
                          {detail.tooltip ? (
                            <Tooltip label={detail.tooltip}>
                              <div
                                className="bi-row-detail"
                                data-ok={rowOk || undefined}
                                data-access={needsFDA || undefined}
                                data-error={rowState === "failed" || undefined}
                              >
                                {detail.text}
                              </div>
                            </Tooltip>
                          ) : (
                            <div
                              className="bi-row-detail"
                              data-ok={rowOk || undefined}
                              data-access={needsFDA || undefined}
                              data-error={rowState === "failed" || undefined}
                            >
                              {detail.text}
                            </div>
                          )}
                        </div>
                      </div>

                      <div className="bi-row-trailing">
                        {showsTarget && row.id && (
                          <span className="bi-row-target onb-import-target" data-shown="">
                            <Select
                              label={labels.targetLabel ?? "Import Into"}
                              value={row.target ?? NEW_PROFILE}
                              closeOnPick
                              align="end"
                              options={[
                                { value: NEW_PROFILE, label: labels.targetNew ?? "New Profile" },
                                ...(importer?.targetChoices ?? []).map((choice) => ({
                                  value: choice.id,
                                  label: choice.name,
                                })),
                              ]}
                              onChange={(value) =>
                                handlers.onSetTarget?.(row.id!, value === NEW_PROFILE ? null : value)
                              }
                            />
                          </span>
                        )}

                        {needsFDA ? (
                          <Button
                            bare
                            className="bi-capsule-btn"
                            onClick={(e) => {
                              e.stopPropagation();
                              handlers.onOpenFullDiskAccess();
                            }}
                          >
                            {labels.openSystemSettings}
                          </Button>
                        ) : rowState === "done" && detail.ok !== false ? (
                          <span className="bi-status-ok">✓ {labels.done}</span>
                        ) : rowState === "importing" || rowState === "waiting" ? (
                          <span className="bi-row-progress">
                            <Spinner size={14} loading />
                            <span>{rowState === "waiting" ? labels.waiting : labels.importing}</span>
                          </span>
                        ) : rowState === "failed" ? (
                          detail.tooltip ? (
                            <Tooltip label={detail.tooltip}>
                              <span className="bi-status-err">{labels.failed}</span>
                            </Tooltip>
                          ) : (
                            <span className="bi-status-err">{labels.failed}</span>
                          )
                        ) : rowState === "done" ? null : (
                          <span className="bi-check" data-checked={checked} data-disabled={!editable || undefined}>
                            <input
                              type="checkbox"
                              className="bi-check-input"
                              aria-label={labels.importFromBrowserAria(row.browserName, row.profileName)}
                              checked={checked}
                              disabled={!editable}
                              onChange={() => {
                                if (row.id) handlers.onToggleProfile(row.id);
                              }}
                            />
                            <span className="bi-check-mark" aria-hidden="true">
                              {checked && <CheckMark size={12} />}
                            </span>
                          </span>
                        )}
                      </div>
                    </div>
                  );
                })
              )}
            </div>
          )}

          {kindChoices.length > 0 && rows.length > 0 && (
            <fieldset className="bi-kinds" aria-label={labels.dataGroupAria}>
              {kindChoices.map((kind) => {
                const active = kinds.includes(kind);
                return (
                  <label
                    key={kind}
                    className="bi-kind-pill"
                    data-kind={kind}
                    data-active={active}
                    data-disabled={!editable || undefined}
                  >
                    <input
                      type="checkbox"
                      className="bi-kind-input"
                      aria-label={labels.kindLabel(kind)}
                      checked={active}
                      disabled={!editable}
                      onChange={() => handlers.onToggleKind(kind)}
                    />
                    <span className="bi-kind-box" data-checked={active} aria-hidden="true">
                      {active && <CheckMark size={12} />}
                    </span>
                    <span className="bi-kind-label">{labels.kindLabel(kind)}</span>
                  </label>
                );
              })}
            </fieldset>
          )}

          {rows.length > 0 && (
            <div className="bi-row bi-sync-row" data-disabled={!historySelected || undefined}>
              <div className="bi-row-copy">
                <div className="bi-row-title">{labels.keepInSyncTitle}</div>
                <div className="bi-row-detail">{labels.keepInSyncDetail}</div>
              </div>
              <Button
                bare
                role="switch"
                aria-label={labels.keepInSyncTitle}
                aria-checked={Boolean(importer?.keepsHistoryInSync)}
                disabled={!editable || !historySelected}
                className="bi-switch"
                data-on={Boolean(importer?.keepsHistoryInSync) && historySelected}
                onClick={handlers.onToggleKeepInSync}
              >
                <span className="bi-switch-thumb" />
              </Button>
            </div>
          )}

          {isFinished && summaryText && (
            <output
              className="bi-summary"
              data-warn={labels.summaryWarns?.() ? "true" : undefined}
              aria-live="polite"
            >
              {summaryText}
            </output>
          )}
          {phase === "failed" && importer?.failure && (
            <output className="bi-note bi-note-center" aria-live="polite">
              {importer.failure}
            </output>
          )}
        </div>
      )}

      {actions}
    </div>
  );
}
