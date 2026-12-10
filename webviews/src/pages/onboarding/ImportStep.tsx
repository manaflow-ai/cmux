// Import from Browsers (Command Palette "Import from browser" 640x520 window and onboarding step).
// Uses the shared modern BrowserImportView (fanned browser icons, interactive profile cards, data
// kind pill toggles, Keep history in sync switch, and inline folder/Keychain explainers) while
// preserving OnboardingPageProvider's direct user-gesture dispatch and localized strings.
import { Button } from "../../ui/Button";
import { Menu, MenuButton, MenuItem, MenuPopup } from "../../ui/Menu";
import { cx } from "../../ui/cx";
import { intl } from "../../ui/intl";
import { BrowserImportView, ImportProgressBar, type BrowserImportLabels } from "./BrowserImportView";
import { OPS, type ImportDataKind, type ImportRow, type ImportState } from "./ops";
import { useOnboarding } from "./parts";
import {
  browserWithProfiles,
  importHasWarnings,
  importProfileLabel,
  importRowDetail,
  importStatus,
  keychainLine,
  kindLabel,
} from "./text";

/** Row slots constant kept for compatibility with onboarding callers. */
export const IMPORT_ROW_SLOTS = 4;

/** The other ways in (another browser's export files, a passwords CSV), in the footer: one button when
 * only the files are offered, else a menu of both. Hidden in place while an explainer shows, so the
 * footer never moves. */
export function ImportSources({ importer }: { importer: ImportState }) {
  const { strings, store } = useOnboarding();
  const explaining = importer.phase === "confirmingPasswords" || importer.phase === "explainingAccess";
  const fromFiles = strings.t("onboarding.import.fromFiles");
  return (
    <div className={cx("onb-footer-sources", explaining && "is-hidden")} inert={explaining}>
      {importer.offersPasswordCSV ? (
        <Menu>
          <MenuButton
            className="ui-btn onb-link-button onb-sources-button"
            label={strings.t("onboarding.import.otherSources")}
          >
            <span>{strings.t("onboarding.import.otherSources")}</span>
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

function listOf(names: string[], language: string): string {
  try {
    return intl.ListFormat(language, { type: "conjunction" }).format(names);
  } catch {
    return intl.ListFormat("en", { type: "conjunction" }).format(names);
  }
}

/** The checked browsers in list order, each with how many of its profiles are checked. */
function checkedBrowsers(importer: ImportState): { name: string; count: number }[] {
  const browsers = new Map<string, { name: string; count: number }>();
  for (const row of importer.rows) {
    if (row.kind !== "profile" || !row.checked || row.needsFullDiskAccess) continue;
    const browser = browsers.get(row.browserName);
    if (browser) browser.count += 1;
    else browsers.set(row.browserName, { name: row.browserName, count: 1 });
  }
  return [...browsers.values()];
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
  const profiles = importer.rows.filter(
    (row): row is Extract<ImportRow, { kind: "profile" }> => row.kind === "profile",
  );
  const currentImporting = profiles.find((row) => row.state.kind === "importing");

  let subtitle = "";
  if (importer.phase === "explainingAccess" || importer.phase === "confirmingPasswords") {
    subtitle = "";
  } else if (importer.phase === "idle" || importer.phase === "detecting") {
    subtitle = status;
  } else if (importer.phase === "importing") {
    subtitle = currentImporting
      ? strings.format("onboarding.import.express.importing", importProfileLabel(currentImporting))
      : "";
  } else if (importer.phase === "ready" || importer.phase === "cancelled") {
    const names = checkedBrowsers(importer).map((browser) => browserWithProfiles(strings, browser.name, browser.count));
    subtitle =
      names.length > 0
        ? strings.format("onboarding.import.express.lead", listOf(names, strings.language))
        : importer.rows.length > 0
          ? strings.t("onboarding.import.express.noneChecked")
          : status;
  }

  const labels: BrowserImportLabels = {
    title: strings.t("onboarding.import.title2"),
    subtitle,
    notSearched: strings.t("onboarding.import.notSearched"),
    checking: strings.t("onboarding.import.detecting"),
    emptyTitle: strings.t("onboarding.import.none"),
    emptyDetail: "",
    folderAccessNeeded: strings.t("onboarding.access.needed"),
    allowAccess: strings.t("onboarding.access.allow"),
    needsFullDiskAccess: strings.t("onboarding.import.fda.subtitle"),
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
      if (needsFDA) return { text: strings.t("onboarding.import.fda.subtitle"), tooltip: null };
      // The title carries the profile name; an idle row needs no second line.
      if (stateKind === "idle") return { text: "", tooltip: null };
      const typedRow = importer.rows.find((candidate) => candidate.kind === "profile" && candidate.id === row.id);
      if (typedRow && typedRow.kind === "profile") {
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
    importProfileLabel: (browserName, profileName) => importProfileLabel({ browserName, profileName }),
    importFromBrowserAria: (browserName, profileName) => importProfileLabel({ browserName, profileName }),
    dataGroupAria: strings.t("onboarding.import.title2"),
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
