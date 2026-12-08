import { describe, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { PHASE1_TITLES } from "./phase1Overhaul";

// The iPhone app names a Mac setting the person must turn on, by the name Settings > Mobile shows. In English that
// name is PHASE1_TITLES's when the layout names one, else the schema's. On 2026-12-06 the Mac showed "Share browser
// session with iPhone" while the phone said "turn on Share Cookies and Site Data on iPhone in cmux Settings > Mobile", a
// row nobody could find.
const repoRoot = fileURLToPath(new URL("../../../../", import.meta.url));
const read = (path: string) => readFileSync(join(repoRoot, path), "utf8");

const schemaTitle = (key: string) => {
  const name = `settings.${key}`;
  const catalog = JSON.parse(
    read(`Packages/macOS/CmuxNext/Sources/CmuxNextSettings/Localizable.xcstrings.d/${name}.xcstrings`),
  ) as {
    strings: Record<string, { localizations: { en: { stringUnit: { value: string } } } }>;
  };
  return catalog.strings[name].localizations.en.stringUnit.value;
};

// Each Mac setting the iPhone app sends the person to, and the phone sources that name it.
const PHONE_NAMED: Record<string, string[]> = {
  "mobile.siteDataHandoff": [
    "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileWorkspaces/NativeBrowserTabs.swift",
    "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileSettings/BrowserSettingsPage.swift",
    "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileOnboarding/PermissionsOnboardingModel.swift",
  ],
};

describe("Mac settings the iPhone names", () => {
  for (const [key, files] of Object.entries(PHONE_NAMED)) {
    test(`${key}: the Mac's Settings page, the palette and the iPhone use one name`, () => {
      const shown = PHASE1_TITLES[key] ?? schemaTitle(key);
      expect(shown).toBe(schemaTitle(key));
      for (const file of files) expect(read(file)).toContain(shown);
    });
  }
});
