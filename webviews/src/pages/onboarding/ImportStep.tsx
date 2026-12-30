// Import from Browsers (Command Palette "Import from browser" 640x520 window and onboarding step).
// Uses the shared modern BrowserImportView (fanned browser icons, interactive profile cards, data
// kind pill toggles, Keep history in sync switch, and inline folder/Keychain explainers) while
// preserving OnboardingPageProvider's direct user-gesture dispatch and localized strings.
import { Button } from "../../ui/Button";
import { Menu, MenuButton, MenuItem, MenuPopup } from "../../ui/Menu";
import { cx } from "../../ui/cx";
import { BrowserImportView, ImportProgressBar, type BrowserImportLabels } from "./BrowserImportView";
import { OPS, type ImportDataKind, type ImportRow, type ImportState } from "./ops";
import { useOnboarding } from "./parts";
import {
  browserWithProfiles,
  checkedBrowsers,
  importHasWarnings,
  importProfileLabel,
  importRowDetail,
  importStatus,
  keychainLine,
  kindLabel,
  listOf,
} from "./text";

/** Row slots constant kept for compatibility with onboarding callers. */
export const IMPORT_ROW_SLOTS = 4;

/** The other ways in (another browser's export files, a passwords CSV), in the footer: one button when
 * only the files are offered, else a menu of both. Hidden in place while an explainer shows, so the
 * footer never moves. */
type ProfileImportRow = Extract<ImportRow, { kind: "profile" }>;

function findImportingProfile(rows: readonly ImportRow[]): ProfileImportRow | undefined {
  for (let i = 0; i < rows.length; i += 1) {
    const row = rows[i]!;
    if (row.kind === "profile" && row.state.kind === "importing") return row;
  }
  return undefined;
}

function findProfileRow(rows: readonly ImportRow[], id: string | undefined): ProfileImportRow | undefined {
  if (id === undefined) return undefined;
  for (let i = 0; i < rows.length; i += 1) {
    const row = rows[i]!;
    if (row.kind === "profile" && row.id === id) return row;
  }
  return undefined;
}

export function ImportSources({ importer }: { importer: ImportState }) {
  const { strings, store } = useOnboarding();
  const explaining = importer.phase === "confirmingPasswords" || importer.phase === "explainingAccess";
  const fromFiles = strings.t("onboarding.import.fromFiles");
  const otherSources = importer.offersPasswordCSV ? strings.t("onboarding.import.otherSources") : "";
  return (
    <div className={cx("onb-footer-sources", explaining && "is-hidden")} inert={explaining}>
      {importer.offersPasswordCSV ? (
        <Menu>
          <MenuButton className="ui-btn onb-link-button onb-sources-button" label={otherSources}>
            <span>{otherSources}</span>
            <span className="onb-sources-chevron" aria-hidden="true" />
          </MenuButton>
          <MenuPopup side="top" align="start">
            <MenuItem onSelect={() => store.call(OPS.fromFiles)}>{fromFiles}</MenuItem>
            <MenuItem onSelect={() => store.call(OPS.passwordsCSV)}>
              {strings.t("onboarding.import.passwordsCSV")}
            </MenuItem>
          </MenuPopup>
        </Menu>
      ) : (
        <Button variant="ghost" size="sm" className="onb-link-button" onClick={() => store.call(OPS.fromFiles)}>
          {fromFiles}
        </Button>
      )}
    </div>
  );
}

export function ProgressBar({ value }: { value: number | null }) {
  return <ImportProgressBar value={value} />;
}

export function ImportStep({
  importer,
  progress,
  offlineLine,
}: {
  importer: ImportState;
  progress: number | null;
  offlineLine?: string | null;
}) {
  const { strings, store } = useOnboarding();
  const status = importStatus(strings, importer);
  let subtitle = "";
  if (importer.phase === "explainingAccess" || importer.phase === "confirmingPasswords") {
    subtitle = "";
  } else if (importer.phase === "idle" || importer.phase === "detecting") {
    subtitle = status;
  } else if (importer.phase === "importing") {
    const currentImporting = findImportingProfile(importer.rows);
    subtitle = currentImporting
      ? strings.format("onboarding.import.express.importing", importProfileLabel(currentImporting))
      : "";
  } else if (importer.phase === "ready" || importer.phase === "cancelled") {
    const checked = checkedBrowsers(importer);
    const names: string[] = [];
    for (let i = 0; i < checked.length; i += 1) {
      const browser = checked[i]!;
      names.push(browserWithProfiles(strings, browser.name, browser.count));
    }
    subtitle =
      names.length > 0
        ? strings.format("onboarding.import.express.lead", listOf(names, strings.language))
        : importer.rows.length > 0
          ? strings.t("onboarding.import.express.noneChecked")
          : status;
  }

  const titleLabel = strings.t("onboarding.import.title2");
  const fdaSubtitle = strings.t("onboarding.import.fda.subtitle");
  const labels: BrowserImportLabels = {
    title: titleLabel,
    subtitle,
    notSearched: strings.t("onboarding.import.notSearched"),
    checking: strings.t("onboarding.import.detecting"),
    emptyTitle: strings.t("onboarding.import.none"),
    emptyDetail: "",
    folderAccessNeeded: strings.t("onboarding.access.needed"),
    allowAccess: strings.t("onboarding.access.allow"),
    needsFullDiskAccess: fdaSubtitle,
    openSystemSettings: strings.t("onboarding.button.openSystemSettings"),
    defaultProfile: "",
    done: strings.t("onboarding.button.done"),
    importing: strings.t("onboarding.button.import"),
    waiting: strings.t("onboarding.import.waiting"),
    failed: strings.t("onboarding.import.rowFailed"),
    keepInSyncTitle: strings.t("onboarding.import.keepInSync"),
    keepInSyncDetail: strings.t("onboarding.import.keepInSync.help"),
    accessTitle: (browserName) => strings.format("onboarding.access.title", browserName),
    accessNone: strings.t("onboarding.access.none"),
    accessHow: (browserName) => strings.format("onboarding.access.how", browserName),
    accessStep1: strings.t("onboarding.access.step1"),
    accessStep2: strings.t("onboarding.access.step2.open"),
    accessNotGranted: (folder) => strings.format("onboarding.access.notGranted", folder),
    consentTitle: strings.t("onboarding.unlock.title"),
    consentLine: (keychainItems, includesFirefox) => keychainLine(strings, keychainItems, includesFirefox),
    consentDenied: strings.t("onboarding.passwords.authDenied"),
    skipPasswords: strings.t("onboarding.button.importWithoutPasswords"),
    passwordsCSV: strings.t("onboarding.import.passwordsCSV"),
    kindLabel: (kind) => kindLabel(strings, kind as ImportDataKind),
    rowDetail: (row, needsFDA) => {
      if (row.kind !== "profile") return { text: "", tooltip: null };
      const stateKind = row.state?.kind ?? "idle";
      if (needsFDA) return { text: fdaSubtitle, tooltip: null };
      // The title carries the profile name; an idle row needs no second line.
      if (stateKind === "idle") return { text: "", tooltip: null };
      const typedRow = findProfileRow(importer.rows, row.id);
      if (typedRow) {
        const detail = importRowDetail(strings, typedRow);
        if (stateKind === "failed") {
          return { text: row.state?.reason || detail.text, tooltip: detail.tooltip };
        }
        if (stateKind === "done" && !detail.text)
          return { text: strings.t("onboarding.import.noDataImported"), tooltip: null, ok: false };
        return detail;
      }
      return { text: "", tooltip: null };
    },
    summaryLine: () => status,
    summaryWarns: () => importHasWarnings(importer.summary),
    targetLabel: strings.t("onboarding.import.target.label"),
    targetNew: strings.t("onboarding.import.target.new"),
    importFromBrowserAria: (browserName, profileName) => importProfileLabel({ browserName, profileName }),
    dataGroupAria: titleLabel,
  };

  return (
    <div className="onb-import">
      <BrowserImportView
        importer={importer}
        variant="standalone"
        explainerProgress={progress}
        showTargets
        offlineLine={offlineLine}
        labels={labels}
        handlers={{
          onToggleProfile: (id) => store.call(OPS.toggleProfile, { id }),
          onToggleKind: (kind) => store.call(OPS.toggleKind, { kind: kind as ImportDataKind }),
          onToggleKeepInSync: () => store.call(OPS.toggleKeepInSync),
          onSetTarget: (id, target) => store.call(OPS.setTarget, { id, target }),
          onAskAccess: (browser) => store.call(OPS.askAccess, { browser }),
          onOpenFullDiskAccess: () => store.call(OPS.openFullDiskAccess),
          onSkipPasswords: () => store.call(OPS.skipPasswords),
          onPasswordsCSV: () => store.call(OPS.passwordsCSV),
        }}
      />
    </div>
  );
}
