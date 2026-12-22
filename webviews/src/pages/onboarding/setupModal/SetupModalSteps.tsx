import { useState, type ReactNode } from "react";
import { Icon } from "../../../agent-session/acpmux/icons/Icon";
import type { Strings } from "../../shared/i18n";
import { Button } from "../../../ui/Button";
import { ScrollArea } from "../../../ui/ScrollArea";
import { Switch } from "../../../ui/Switch";
import { Skeleton } from "../../../ui/Skeleton";
import { COMPUTER_USE_TILE } from "../../../agent-session/acpmux/toolMentionTiles";
import { BrowserIconStack } from "../BrowserIconStack";
import {
  browserHeaderIcons,
  formatImmersiveCounts,
  IMPORT_KIND_LABELS,
  isActualWebBrowserRow,
  useDarkTemplateIcons,
  type BrowserImportRow,
  type BrowserImportState,
} from "../browserImportModel";
import { CMUX_DARK_ICON_DATA_URI } from "../immersive/SplashBezelBounceStage";
import mobileIphonePreview from "../immersive/assets/mobile-iphone-preview.webp";
import chatPreview from "./assets/composer.webp";
import terminalPreview from "./assets/idle-terminal.webp";
import type { SetupCallFn, SetupModalPayload } from "./types";

function DoneCheckIcon() {
  return (
    <svg
      width="12"
      height="12"
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.8"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
    >
      <path d="M3.5 8.4L6.6 11.5L12.6 4.8" />
    </svg>
  );
}

function rowStatusText(row: BrowserImportRow): { text: string; tone: "warn" | "error" | "done" | "muted" } | null {
  if (row.kind === "awaiting") {
    return null;
  }
  const st = row.state?.kind ?? "idle";
  if (st === "done") {
    return { text: formatImmersiveCounts(row.state?.counts).replace(/ · /g, ", ") || "Imported", tone: "done" };
  }
  if (st === "importing") {
    const label = row.state?.dataKind
      ? (IMPORT_KIND_LABELS[row.state.dataKind] ?? row.state.dataKind).toLowerCase()
      : null;
    return { text: label ? `Importing ${label}...` : "Importing...", tone: "muted" };
  }
  if (st === "waiting") {
    return { text: "Waiting", tone: "muted" };
  }
  if (st === "failed") {
    return { text: row.state?.reason || "Couldn't read", tone: "error" };
  }
  if (row.needsFullDiskAccess) {
    return { text: "Needs Full Disk Access", tone: "warn" };
  }
  return null;
}

function OptionsStep({
  title,
  subtitle,
  artwork,
  reserveRows,
  children,
}: {
  title: string;
  subtitle: string;
  artwork?: ReactNode;
  reserveRows: boolean;
  children: ReactNode;
}) {
  return (
    <div className="sm-content-stage sm-options-stage">
      <div className="sm-stage-head">
        {artwork}
        <h1 id="sm-step-title" className="imm-card-title sm-stage-title">
          {title}
        </h1>
        <p className="imm-card-sub sm-stage-sub">{subtitle}</p>
      </div>
      <ScrollArea className="sm-import-scroll" viewportClassName="sm-import-viewport">
        <div className="sm-options-scroll" data-reserve-rows={reserveRows}>
          {children}
        </div>
      </ScrollArea>
    </div>
  );
}

function BrowserList({ children, detecting }: { children: ReactNode; detecting: boolean }) {
  return (
    <ScrollArea className="sm-group-card sm-browser-list" viewportClassName="sm-import-viewport">
      <ul aria-label="Detected browsers" aria-busy={detecting}>
        {children}
      </ul>
    </ScrollArea>
  );
}

function BrowserListSkeleton({ strings }: { strings: Strings }) {
  return (
    <output
      className="sm-group-card sm-browser-list"
      aria-busy="true"
      aria-label={strings.t("onboarding.imm.import.checking")}
    >
      {[76, 112, 58, 88].map((width) => (
        <span key={width} className="sm-browser-row" aria-hidden="true">
          <span className="sm-browser-row-btn">
            <Skeleton className="sm-browser-icon" />
            <Skeleton shape="line" style={{ width }} />
          </span>
        </span>
      ))}
    </output>
  );
}

export function ImportStepPane({
  strings,
  state,
  call,
  detecting,
}: {
  strings: Strings;
  state: SetupModalPayload;
  call: SetupCallFn;
  detecting: boolean;
}) {
  const imp = state.importer as unknown as BrowserImportState;
  const rows = (imp.rows ?? []).filter(isActualWebBrowserRow);
  // The host starts detection when setup opens and keeps the last results during permission rechecks.
  const loading = detecting && rows.length === 0;
  const [reserveRows] = useState(loading);
  const darkTemplateSrcs = useDarkTemplateIcons(rows);
  const consent = imp.phase === "confirmingPasswords" ? (imp.consent ?? null) : null;
  const selectedKinds = new Set(imp.kinds ?? []);
  const kindChoices = imp.kindChoices ?? [];

  if (consent) {
    const items = consent.keychainItems.length > 0 ? consent.keychainItems.join(", ") : "your browser passwords";
    return (
      <div className="sm-content-stage">
        <div className="sm-stage-head">
          <h1 id="sm-step-title" className="imm-card-title sm-stage-title">
            Unlock saved passwords
          </h1>
          <p className="imm-card-sub sm-stage-sub">
            macOS Keychain will ask permission to read {items}
            {consent.includesFirefox ? " and Firefox logins" : ""}.
          </p>
        </div>

        <div className="sm-group-card sm-import-subcard">
          {consent.denied && (
            <p className="sm-import-warn">Keychain authorization was canceled. You can retry or skip passwords.</p>
          )}
          <div className="sm-import-sub-actions">
            <Button
              bare
              type="button"
              className="imm-primary-full sm-primary-cta"
              disabled={consent.authorizing}
              onClick={() => call("cmux.onboarding.import.start")}
            >
              <span>{consent.authorizing ? "Authorizing..." : "Begin Importing"}</span>
            </Button>
            <Button
              bare
              type="button"
              className="imm-quiet-link"
              disabled={consent.authorizing}
              onClick={() => call("cmux.onboarding.import.skipPasswords")}
            >
              Import Without Passwords
            </Button>
            {imp.offersPasswordCSV && (
              <Button
                bare
                type="button"
                className="imm-quiet-link"
                disabled={consent.authorizing}
                onClick={() => call("cmux.onboarding.import.passwordsCSV")}
              >
                Import Passwords from CSV
              </Button>
            )}
          </div>
        </div>
      </div>
    );
  }

  const summaryText = imp.summary?.counts
    ? formatImmersiveCounts(imp.summary.counts).replace(/ · /g, ", ") || "Browser import complete."
    : null;

  const icons = browserHeaderIcons(rows, darkTemplateSrcs);
  return (
    <OptionsStep
      reserveRows={reserveRows}
      title="Import Browser Data"
      subtitle="Bring your history, bookmarks, extensions, and sign-ins into cmux’s built-in browser."
      artwork={
        (icons.length > 0 || loading || reserveRows) && (
          <div className="bi-root" data-variant="immersive">
            {icons.length > 0 || loading ? (
              <BrowserIconStack icons={icons} />
            ) : (
              <div className="bi-icon-stack sm-browser-fallback" aria-hidden="true">
                <Icon name="browser" size={32} />
              </div>
            )}
          </div>
        )
      }
    >
      {loading ? (
        <BrowserListSkeleton strings={strings} />
      ) : rows.length === 0 ? (
        <div className="sm-group-card sm-import-empty">
          <span className="sm-import-empty-title">No browser profiles detected</span>
          <span className="sm-import-empty-sub">You can import exported bookmarks or history files anytime.</span>
        </div>
      ) : (
        <BrowserList detecting={detecting}>
          {rows.map((row, idx) => {
            const key = row.id ?? row.browser ?? `${row.browserName}-${idx}`;
            const isAwaiting = row.kind === "awaiting";
            const rowState = row.state?.kind ?? "idle";
            const needsFDA = Boolean(row.needsFullDiskAccess) && rowState === "idle";
            const missingHelper = needsFDA && (row.browser !== "safari" || state.safariHelperAvailable !== true);
            const status = missingHelper
              ? { text: strings.t("onboarding.setup.safari.unavailable"), tone: "muted" }
              : rowStatusText(row);
            const isChecked = Boolean(row.checked) && !needsFDA && !isAwaiting;
            const canToggle = !isAwaiting && !needsFDA && imp.editable && rowState === "idle" && Boolean(row.id);
            const iconSrc = row.icon?.src ?? CMUX_DARK_ICON_DATA_URI;
            const invertIcon =
              Boolean(row.icon?.template) || (row.icon?.src ? darkTemplateSrcs.has(row.icon.src) : false);
            const showProfile = Boolean(row.profileName && row.profileName !== row.browserName);

            const handleRowClick = () => {
              if (isAwaiting && row.browser) {
                call("cmux.onboarding.import.askAccess", { browser: row.browser });
              } else if (needsFDA && !missingHelper) {
                call("cmux.onboarding.import.openFullDiskAccess");
              } else if (canToggle && row.id) {
                call("cmux.onboarding.import.toggleProfile", { id: row.id });
              }
            };

            return (
              <li key={key} className="sm-browser-row" data-checked={isChecked}>
                <Button
                  bare
                  type="button"
                  className="sm-browser-row-btn"
                  disabled={detecting || missingHelper || (!isAwaiting && !needsFDA && !canToggle)}
                  aria-label={isAwaiting ? `Allow Access to ${row.browserName} folder` : undefined}
                  aria-pressed={canToggle ? isChecked : undefined}
                  onClick={handleRowClick}
                >
                  <span className="sm-browser-icon-wrap" aria-hidden="true">
                    <img
                      className="sm-browser-icon"
                      src={iconSrc}
                      alt=""
                      width={28}
                      height={28}
                      data-invert={invertIcon}
                    />
                    {row.avatar?.src && (
                      <img className="sm-browser-avatar" src={row.avatar.src} alt="" width={12} height={12} />
                    )}
                  </span>

                  <span className="sm-browser-meta">
                    <span className="sm-browser-title-line">
                      <span className="sm-browser-name">{row.browserName}</span>
                      {showProfile && <span className="sm-browser-profile">{row.profileName}</span>}
                    </span>
                    {status && (
                      <span className="sm-browser-status" data-tone={status.tone}>
                        {status.text}
                      </span>
                    )}
                  </span>

                  {missingHelper ? null : isAwaiting || needsFDA ? (
                    <span className="sm-row-pill">Allow Access</span>
                  ) : rowState === "done" ? (
                    <span className="sm-row-done" aria-label="Imported">
                      <DoneCheckIcon />
                    </span>
                  ) : rowState === "importing" || rowState === "waiting" ? (
                    <span className="sm-row-progress">{rowState === "waiting" ? "Waiting" : "Importing"}</span>
                  ) : (
                    <span className="sm-check-box" data-checked={isChecked} aria-hidden="true">
                      {isChecked && <DoneCheckIcon />}
                    </span>
                  )}
                </Button>
              </li>
            );
          })}
        </BrowserList>
      )}

      {summaryText && (
        <div
          className="sm-import-summary"
          data-warn={Boolean(imp.summary?.someFailed || imp.summary?.passwordsNotRead)}
        >
          {summaryText}
        </div>
      )}

      {kindChoices.length > 0 && (
        <div className="sm-import-section">
          <div className="sm-setting-label">Include</div>
          <fieldset className="sm-kind-chips" aria-label="Data to import" disabled={!imp.editable}>
            {kindChoices.map((kind) => {
              const on = selectedKinds.has(kind);
              const label = IMPORT_KIND_LABELS[kind] ?? kind;
              return (
                <label key={kind} className="sm-kind-chip">
                  <input
                    type="checkbox"
                    className="bi-kind-input"
                    aria-label={label}
                    checked={on}
                    onChange={() => call("cmux.onboarding.import.toggleKind", { kind })}
                  />
                  <span className="sm-kind-check" data-active={on} aria-hidden="true">
                    {on && <DoneCheckIcon />}
                  </span>
                  <span>{label}</span>
                </label>
              );
            })}
          </fieldset>
        </div>
      )}

      <div className="sm-sync-row">
        <div className="sm-sync-copy">
          <div id="sm-sync-label" className="sm-sync-title">
            Keep history in sync
          </div>
          <div className="sm-sync-detail">Automatically mirror new browser history into cmux.</div>
        </div>
        <Switch
          nativeButton
          render={<button type="button" aria-labelledby="sm-sync-label" />}
          className="ui-switch-tahoe"
          size="sm"
          aria-labelledby="sm-sync-label"
          checked={imp.keepsHistoryInSync}
          disabled={!imp.editable}
          onCheckedChange={() => call("cmux.onboarding.import.toggleKeepInSync")}
        />
      </div>
    </OptionsStep>
  );
}

export function MobileQRStepPane({ state }: { state: SetupModalPayload }) {
  return (
    <div className="sm-mobile-split">
      <div className="imm-mobile-left sm-mobile-left">
        <div className="imm-mobile-header">
          <img
            className="imm-card-icon imm-perms-icon sm-mobile-app-icon"
            src={CMUX_DARK_ICON_DATA_URI}
            alt="cmux"
            width={56}
            height={56}
          />
          <h1 id="sm-step-title" className="imm-card-title imm-mobile-title">
            Get cmux on your phone
          </h1>
          <p className="imm-card-sub imm-mobile-sub">Follow running agents and reply from anywhere.</p>
        </div>

        <div className="imm-mobile-qr-hero">
          {state.mobileQRDataURI && (
            <div className="imm-mobile-qr-plate">
              <img
                className="imm-qr-img sm-qr-img"
                src={state.mobileQRDataURI}
                alt={`QR code for ${state.mobileQRURL}`}
                width={150}
                height={150}
                draggable={false}
              />
            </div>
          )}
          <span className="imm-mobile-url">cmux.com/ios</span>
        </div>
      </div>

      <img className="sm-mobile-phone" src={mobileIphonePreview} alt="" width={640} height={1319} draggable={false} />
    </div>
  );
}

export function PermissionsStepPane({ state, call }: { state: SetupModalPayload; call: SetupCallFn }) {
  const cu = state.computerUse;
  const a11yRow = cu.rows.find((r) => r.pane === "accessibility");
  const shotRow = cu.rows.find((r) => r.pane === "screenRecording");
  const a11yGranted = a11yRow?.control === "done";
  const shotGranted = shotRow?.control === "done";

  return (
    <div className="sm-center-stage">
      <div className="imm-card-header">
        <img className="imm-card-icon imm-perms-icon" src={COMPUTER_USE_TILE} alt="" />
        <h1 id="sm-step-title" className="imm-card-title">
          Enable Computer Use
        </h1>
        <p className="imm-card-sub">Let agents see your screen, navigate windows, and click in your apps.</p>
      </div>

      <div className="imm-perm-list sm-perm-list">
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
          {a11yGranted ? (
            <span className="imm-perm-done">
              Done
              <DoneCheckIcon />
            </span>
          ) : (
            <Button
              bare
              type="button"
              className="imm-perm-allow"
              onClick={() => call("cmux.onboarding.computerUse.allow", { pane: "accessibility" })}
            >
              Allow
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
            <div className="imm-perm-title">Screen Recording</div>
            <div className="imm-perm-detail">
              {cu.confirmsCapture
                ? "Allowed. macOS asks once more on first screen capture."
                : "Lets agents see the window they work in"}
            </div>
          </div>
          {shotGranted ? (
            <span className="imm-perm-done">
              Done
              <DoneCheckIcon />
            </span>
          ) : (
            <Button
              bare
              type="button"
              className="imm-perm-allow"
              onClick={() => call("cmux.onboarding.computerUse.allow", { pane: "screenRecording" })}
            >
              Allow
            </Button>
          )}
        </div>

        {cu.note && (
          <div className="imm-settings-wait">
            <span className="imm-settings-wait-detail">
              {cu.note === "helperFailed"
                ? "The Computer Use helper did not respond."
                : cu.note === "helperVersionMismatch"
                  ? "Computer Use helper version mismatch. Update cmux to align versions."
                  : cu.note === "unavailable"
                    ? "Computer Use helper is unavailable in this build."
                    : "Allowing a permission turns Computer Use on automatically."}
            </span>
            {cu.showsRestart && (
              <Button
                bare
                type="button"
                className="imm-subtle-capsule"
                onClick={() => call("cmux.onboarding.computerUse.restart")}
              >
                Restart Helper
              </Button>
            )}
          </div>
        )}
      </div>
    </div>
  );
}

export function PreviewHeading({ title, children }: { title: string; children: ReactNode }) {
  return (
    <div className="imm-card-header sm-preview-heading">
      <h1 id="sm-step-title" className="imm-card-title" dir="auto">
        {title}
      </h1>
      <p className="imm-card-sub" dir="auto">
        {children}
      </p>
    </div>
  );
}

export function WorkStyleStepPane({
  state,
  call,
  strings,
}: {
  state: SetupModalPayload;
  call: SetupCallFn;
  strings: Strings;
}) {
  const active = state.makeItYours.workStyle;
  return (
    <div className="sm-content-stage sm-work">
      <PreviewHeading title={strings.t("onboarding.setup.work.title")}>
        {strings.t("onboarding.setup.work.default")}
        <br />
        {strings.t("onboarding.setup.work.settings")}
      </PreviewHeading>
      <div className="imm-wf-grid sm-wf-grid">
        <Button
          bare
          type="button"
          className="sm-wf-card"
          aria-pressed={active === "terminal"}
          onClick={() => call("cmux.onboarding.makeItYours.workStyle", { value: "terminal" })}
        >
          <div className="imm-wf-preview sm-wf-preview" aria-hidden="true">
            <img src={terminalPreview} alt="" draggable={false} />
          </div>
          <div className="imm-wf-copy">
            <div className="imm-wf-name">Terminal{active === "terminal" && <Icon name="status.check" size={14} />}</div>
            <div className="imm-wf-desc" dir="auto">
              {strings.t("onboarding.setup.work.terminal")}
            </div>
          </div>
        </Button>

        <Button
          bare
          type="button"
          className="sm-wf-card"
          aria-pressed={active === "gui"}
          onClick={() => call("cmux.onboarding.makeItYours.workStyle", { value: "gui" })}
        >
          <div className="imm-wf-preview sm-wf-preview" aria-hidden="true">
            <img src={chatPreview} alt="" draggable={false} />
          </div>
          <div className="imm-wf-copy">
            <div className="imm-wf-name">Chat{active === "gui" && <Icon name="status.check" size={14} />}</div>
            <div className="imm-wf-desc" dir="auto">
              {strings.t("onboarding.setup.work.chat")}
            </div>
          </div>
        </Button>
      </div>
    </div>
  );
}
