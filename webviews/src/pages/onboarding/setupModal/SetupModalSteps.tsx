import type { ReactNode } from "react";
import { Button } from "../../../ui/Button";
import { Tooltip } from "../../../ui/Tooltip";
import { checkedStep, samplePoints, textSizeChoices } from "../../../ui/textSize";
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
import type { MakeItYoursMaterial } from "../ops";
import { CMUX_DARK_ICON_DATA_URI } from "../immersive/SplashBezelBounceStage";
import mobileIphonePreview from "../immersive/assets/mobile-iphone-preview.webp";
import chatPreview from "./assets/composer.webp";
import terminalPreview from "./assets/idle-terminal.webp";
import flatPreview from "./assets/window-flat.webp";
import shellPreview from "./assets/window-shell.webp";
import tabSheetPreview from "./assets/window-tab-sheet.webp";
import type { ChromeStyleId, SetupCallFn, SetupModalPayload } from "./types";

const CHROME_STYLES: ReadonlyArray<{ id: ChromeStyleId; name: string; preview: string }> = [
  { id: "flat", name: "Flat", preview: flatPreview },
  { id: "shell", name: "Shell", preview: shellPreview },
  { id: "connected-tab-sheet", name: "Tab sheet", preview: tabSheetPreview },
];

const MATERIAL_LABELS: Record<MakeItYoursMaterial, string> = {
  none: "Solid",
  frosted: "Frosted",
  glass: "Glass",
  "glass-clear": "Clear",
};

const DENSITY_BODY_POINTS: Record<string, number> = {
  compact: 12,
  cozy: 13,
  default: 13,
  standard: 13,
  comfortable: 14,
  spacious: 14,
};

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
  children,
}: {
  title: string;
  subtitle: string;
  artwork?: ReactNode;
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
      <div className="sm-options-scroll">{children}</div>
    </div>
  );
}

export function ImportStepPane({ state, call }: { state: SetupModalPayload; call: SetupCallFn }) {
  const imp = state.importer as unknown as BrowserImportState;
  const rows = (imp.rows ?? []).filter(isActualWebBrowserRow);
  const darkTemplateSrcs = useDarkTemplateIcons(rows);
  const access = imp.phase === "explainingAccess" ? (imp.access ?? null) : null;
  const consent = imp.phase === "confirmingPasswords" ? (imp.consent ?? null) : null;
  const selectedKinds = new Set(imp.kinds ?? []);
  const kindChoices = imp.kindChoices ?? [];

  if (access) {
    return (
      <div className="sm-content-stage">
        <div className="sm-stage-head">
          <h1 id="sm-step-title" className="imm-card-title sm-stage-title">
            Allow access to {access.browserName}
          </h1>
          <p className="imm-card-sub sm-stage-sub">
            To import from {access.browserName}, give cmux access to its profile folder.
          </p>
        </div>

        <div className="sm-group-card sm-import-subcard">
          <div className="sm-import-path">{access.folder}</div>
          {access.notGranted && (
            <p className="sm-import-warn">cmux didn't get access. Choose {access.folder} in the file picker.</p>
          )}
          <div className="sm-import-sub-actions">
            <Button
              bare
              type="button"
              className="imm-primary-full sm-primary-cta"
              disabled={access.requesting}
              onClick={() => call("cmux.onboarding.import.continueAccess")}
            >
              <span>{access.requesting ? "Waiting for folder..." : "Choose Folder"}</span>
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
              onClick={() => call("cmux.onboarding.import.cancelAccess")}
            >
              Back to browsers
            </Button>
          </div>
        </div>
      </div>
    );
  }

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
      title="Import Browser Data"
      subtitle="Bring your history, bookmarks, extensions, and sign-ins into cmux’s built-in browser."
      artwork={
        icons.length > 0 && (
          <div className="bi-root" data-variant="immersive">
            <BrowserIconStack icons={icons} />
          </div>
        )
      }
    >
      {imp.phase === "idle" || imp.phase === "detecting" ? (
        <div className="sm-group-card sm-import-empty">Checking installed browsers...</div>
      ) : rows.length === 0 ? (
        <div className="sm-group-card sm-import-empty">
          <span className="sm-import-empty-title">No browser profiles detected</span>
          <span className="sm-import-empty-sub">You can import exported bookmarks or history files anytime.</span>
        </div>
      ) : (
        <div className="sm-group-card sm-browser-list" role="list" aria-label="Detected browsers">
          {rows.map((row, idx) => {
            const key = row.id ?? row.browser ?? `${row.browserName}-${idx}`;
            const status = rowStatusText(row);
            const isAwaiting = row.kind === "awaiting";
            const rowState = row.state?.kind ?? "idle";
            const needsFDA = Boolean(row.needsFullDiskAccess) && rowState === "idle";
            const isChecked = Boolean(row.checked) && !needsFDA && !isAwaiting;
            const canToggle = !isAwaiting && !needsFDA && imp.editable && rowState === "idle" && Boolean(row.id);
            const iconSrc = row.icon?.src ?? CMUX_DARK_ICON_DATA_URI;
            const invertIcon =
              Boolean(row.icon?.template) || (row.icon?.src ? darkTemplateSrcs.has(row.icon.src) : false);
            const showProfile = Boolean(row.profileName && row.profileName !== row.browserName);

            const handleRowClick = () => {
              if (isAwaiting && row.browser) {
                call("cmux.onboarding.import.askAccess", { browser: row.browser });
              } else if (needsFDA) {
                call("cmux.onboarding.import.openFullDiskAccess");
              } else if (canToggle && row.id) {
                call("cmux.onboarding.import.toggleProfile", { id: row.id });
              }
            };

            return (
              <div key={key} className="sm-browser-row" role="listitem" data-checked={isChecked}>
                <Button
                  bare
                  type="button"
                  className="sm-browser-row-btn"
                  disabled={!isAwaiting && !needsFDA && !canToggle}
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

                  {isAwaiting || needsFDA ? (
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
              </div>
            );
          })}
        </div>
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
          <div className="sm-kind-chips" role="group" aria-label="Data to import">
            {kindChoices.map((kind) => {
              const on = selectedKinds.has(kind);
              const label = IMPORT_KIND_LABELS[kind] ?? kind;
              return (
                <Button
                  bare
                  key={kind}
                  type="button"
                  className="sm-kind-chip"
                  role="checkbox"
                  aria-checked={on}
                  disabled={!imp.editable}
                  onClick={() => call("cmux.onboarding.import.toggleKind", { kind })}
                >
                  <span className="sm-kind-check" data-active={on} aria-hidden="true">
                    {on && <DoneCheckIcon />}
                  </span>
                  <span>{label}</span>
                </Button>
              );
            })}
          </div>
        </div>
      )}

      <div className="sm-sync-row">
        <div className="sm-sync-copy">
          <div className="sm-sync-title">Keep history in sync</div>
          <div className="sm-sync-detail">Automatically mirror new browser history into cmux.</div>
        </div>
        <Button
          bare
          type="button"
          role="switch"
          aria-checked={imp.keepsHistoryInSync}
          aria-label="Keep history in sync"
          className="imm-switch"
          data-on={imp.keepsHistoryInSync}
          disabled={!imp.editable}
          onClick={() => call("cmux.onboarding.import.toggleKeepInSync")}
        >
          <span className="imm-switch-thumb" />
        </Button>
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
          <div className="imm-mobile-qr-plate">
            {state.mobileQRDataURI ? (
              <img
                className="imm-qr-img sm-qr-img"
                src={state.mobileQRDataURI}
                alt={`QR code for ${state.mobileQRURL}`}
                width={188}
                height={188}
              />
            ) : (
              <div className="sm-qr-placeholder" />
            )}
          </div>
          <span className="imm-mobile-url">cmux.com/ios</span>
        </div>
      </div>

      <div className="imm-mobile-right sm-mobile-right" aria-hidden="true">
        <div className="imm-mobile-phone-mask sm-mobile-phone-mask">
          <img
            className="imm-mobile-phone-img"
            src={mobileIphonePreview}
            alt=""
            width={206}
            height={424}
            draggable={false}
          />
        </div>
      </div>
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

export function WorkStyleStepPane({ state, call }: { state: SetupModalPayload; call: SetupCallFn }) {
  const active = state.makeItYours.workStyle;

  return (
    <div className="sm-content-stage">
      <div className="sm-stage-head">
        <h1 id="sm-step-title" className="imm-card-title sm-stage-title">
          Choose your work style
        </h1>
        <p className="imm-card-sub sm-stage-sub">
          Choose what opens in new workspaces and tabs. Change it anytime in Settings under Work Style.
        </p>
      </div>

      <div className="imm-wf-grid sm-wf-grid">
        <Button
          bare
          type="button"
          className="imm-wf-card sm-wf-card"
          data-active={active === "terminal"}
          aria-pressed={active === "terminal"}
          onClick={() => call("cmux.onboarding.makeItYours.workStyle", { value: "terminal" })}
        >
          <div className="imm-wf-preview sm-wf-preview" aria-hidden="true">
            <img src={terminalPreview} alt="" draggable={false} />
          </div>
          <div className="imm-wf-copy">
            <div className="imm-wf-name">Terminal</div>
            <div className="imm-wf-desc">
              ⌘N and ⌘T open a terminal for commands and CLI agents.
            </div>
          </div>
        </Button>

        <Button
          bare
          type="button"
          className="imm-wf-card sm-wf-card"
          data-active={active === "gui"}
          aria-pressed={active === "gui"}
          onClick={() => call("cmux.onboarding.makeItYours.workStyle", { value: "gui" })}
        >
          <div className="imm-wf-preview sm-wf-preview" aria-hidden="true">
            <img src={chatPreview} alt="" draggable={false} />
          </div>
          <div className="imm-wf-copy">
            <div className="imm-wf-name">Chat</div>
            <div className="imm-wf-desc">
              ⌘N and ⌘T open a chat for agents, commands, and URLs.
            </div>
          </div>
        </Button>
      </div>
    </div>
  );
}

export function MakeItYoursStepPane({ state, call }: { state: SetupModalPayload; call: SetupCallFn }) {
  const m = state.makeItYours;
  const coreIds = new Set(["compact", "cozy", "default", "standard", "comfortable"]);
  const filteredDensities = m.densities.filter((d) => coreIds.has(d.id.toLowerCase()));
  const visibleDensities = filteredDensities.length >= 2 ? filteredDensities : m.densities;

  const densityBodyPoints = DENSITY_BODY_POINTS[m.density] ?? 13;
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
    call("cmux.onboarding.makeItYours.textSize", { value: choice.points });
  };

  const paintings = m.backgrounds.filter((bg) => bg.id !== "daily" && !bg.id.startsWith("shader:"));
  const shaders = m.backgrounds.filter((bg) => bg.id.startsWith("shader:"));
  const featuredBackgrounds =
    shaders.length > 0
      ? [...paintings.slice(0, 5), ...shaders.slice(0, 3), ...paintings.slice(5, 8)]
      : paintings.slice(0, 11);
  const activeBg = m.backgrounds.find((bg) => bg.id === m.background);
  const activeIsLive = Boolean(activeBg?.id.startsWith("shader:"));
  const activeBackgroundName = activeBg ? `${activeBg.name || activeBg.id}${activeIsLive ? " (Live)" : ""}` : "";
  const hasBackdrop = m.background !== null;

  return (
    <OptionsStep title="Make cmux yours" subtitle="Use Peek to see your changes in the workspace.">
      <div className="sm-window-section">
        <div className="sm-setting-label" id="sm-window-label">
          Window style
        </div>
        <div className="sm-window-options" role="radiogroup" aria-labelledby="sm-window-label">
          {CHROME_STYLES.map((style) => (
            <label className="sm-window-choice" key={style.id}>
              <input
                type="radio"
                name="window-style"
                value={style.id}
                checked={state.chromeStyle === style.id}
                onChange={() =>
                  call("cmux.onboarding.makeItYours.chromeStyle", { value: style.id })
                }
              />
              <img className="sm-window-preview" src={style.preview} width={918} height={398} alt="" draggable={false} />
              <span className="sm-window-caption">
                {style.name}
                {state.chromeStyle === style.id && <DoneCheckIcon />}
              </span>
            </label>
          ))}
        </div>
      </div>

      <div className="sm-yours-group">
        {visibleDensities.length > 0 && (
          <div className="sm-setting-row">
            <div className="sm-setting-label">Density</div>
            <div className="imm-seg-control sm-seg-uniform" role="radiogroup" aria-label="Density">
              {visibleDensities.map((d) => {
                const label =
                  d.id.toLowerCase() === "cozy" || d.name === "Default" ? "Standard" : d.name;
                return (
                  <Button
                    bare
                    key={d.id}
                    type="button"
                    role="radio"
                    aria-checked={m.density === d.id}
                    className="imm-seg-btn sm-seg-btn"
                    data-active={m.density === d.id}
                    onClick={() => call("cmux.onboarding.makeItYours.density", { value: d.id })}
                  >
                    {label}
                  </Button>
                );
              })}
            </div>
          </div>
        )}

        <div className="sm-setting-row">
          <div className="sm-setting-label">Text size</div>
          <div className="imm-textsize-slider-wrap sm-textsize-uniform">
            <Button
              bare
              type="button"
              className="imm-textsize-a imm-textsize-a--sm"
              aria-label="Smaller text size"
              disabled={activeSizeIndex <= 0}
              onClick={() => selectSizeByIndex(activeSizeIndex - 1)}
            >
              A
            </Button>
            <div className="imm-textsize-track">
              <div className="imm-textsize-rail" aria-hidden="true" />
              <div className="imm-textsize-ticks" aria-hidden="true">
                {sizeChoices.map((choice, idx) => (
                  <span
                    key={choice.step}
                    className="imm-textsize-tick"
                    data-active={idx === activeSizeIndex}
                  />
                ))}
              </div>
              <div
                className="imm-textsize-thumb"
                aria-hidden="true"
                style={{
                  left: `${(activeSizeIndex / Math.max(1, sizeChoices.length - 1)) * 100}%`,
                }}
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
            <Button
              bare
              type="button"
              className="imm-textsize-a imm-textsize-a--lg"
              aria-label="Larger text size"
              disabled={activeSizeIndex >= sizeChoices.length - 1}
              onClick={() => selectSizeByIndex(activeSizeIndex + 1)}
            >
              A
            </Button>
            <span className="imm-textsize-pt sm-tabular-pt" dir="ltr">
              {displayPoints} pt
            </span>
          </div>
        </div>
      </div>

      <div className="sm-backdrop-section">
        <div className="sm-backdrop-head">
          <div className="sm-setting-label">Background</div>
          {activeBackgroundName && <div className="sm-backdrop-name">{activeBackgroundName}</div>}
        </div>

        <div className="sm-bg-grid">
          <Tooltip /* tooltip-allow: tile shows picture without name */ label="None">
            <Button
              bare
              type="button"
              className="sm-bg-tile-btn"
              aria-pressed={m.background === null}
              onClick={() => call("cmux.onboarding.makeItYours.background", { id: null })}
            >
              <span className="sm-bg-tile">
                <span className="imm-bg-none-label">None</span>
              </span>
            </Button>
          </Tooltip>
          {featuredBackgrounds.map((bg) => {
            const isLive = bg.id.startsWith("shader:");
            const bgLabel = bg.name || bg.id;
            const tooltipLabel = isLive ? `${bgLabel} (Live)` : bgLabel;
            return (
              <Tooltip
                key={bg.id}
                /* tooltip-allow: tile shows picture without name */ label={tooltipLabel}
              >
                <Button
                  bare
                  type="button"
                  className="sm-bg-tile-btn"
                  aria-pressed={m.background === bg.id}
                  aria-label={tooltipLabel}
                  onClick={() => call("cmux.onboarding.makeItYours.background", { id: bg.id })}
                >
                  <span className="sm-bg-tile">
                    {bg.preview ? (
                      <img src={bg.preview.src} alt={bgLabel} />
                    ) : (
                      <span className="imm-bg-none-label">{bgLabel}</span>
                    )}
                    {isLive && (
                      <svg className="sm-live-icon" viewBox="0 0 16 16" aria-hidden="true">
                        <circle cx="8" cy="8" r="5.75" fill="none" stroke="currentColor" />
                        <path d="M6.5 5.25 11 8l-4.5 2.75Z" fill="currentColor" />
                      </svg>
                    )}
                  </span>
                </Button>
              </Tooltip>
            );
          })}
        </div>

        {hasBackdrop && m.materials.length > 0 && (
          <div className="sm-setting-row">
            <div className="sm-setting-label">Surface blur</div>
            <div
              className="imm-seg-control sm-seg-uniform"
              role="radiogroup"
              aria-label="Surface blur"
            >
              {m.materials.map((mat) => (
                <Button
                  bare
                  key={mat}
                  type="button"
                  role="radio"
                  aria-checked={(m.material ?? "frosted") === mat}
                  className="imm-seg-btn sm-seg-btn"
                  data-active={(m.material ?? "frosted") === mat}
                  onClick={() => call("cmux.onboarding.makeItYours.material", { value: mat })}
                >
                  {MATERIAL_LABELS[mat]}
                </Button>
              ))}
            </div>
          </div>
        )}
      </div>
    </OptionsStep>
  );
}
