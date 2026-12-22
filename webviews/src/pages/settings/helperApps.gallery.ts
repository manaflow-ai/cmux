// l10n-allow-file: gallery fixtures, not shipped UI.
// Settings > Extensions > Helper Apps (HelperAppsCard): the sample cmux carries, then each helper the person added.
import { settingsPageEntry, type PageFixtureStep } from "../../gallery/format";

const CLOCK = '[data-helper-app="7WLXT3NR37.dev.example.clock"]';
const shown: PageFixtureStep = { selector: CLOCK, action: "wait" };

export default settingsPageEntry({
  id: "pages.settings-helper-apps",
  title: "Settings Helper Apps",
  area: "Settings",
  height: 560,
  covers: ["pages/settings/components/HelperAppsCard.tsx#HelperAppsCard"],
  anchors: [{ selector: '[data-card="helperApps"]' }],
  variants: {
    default: {
      section: "extensions",
      steps: [shown, { selector: `${CLOCK} [data-helper-app-action="open"]`, action: "focus" }],
      note: "The sample helper first, without Remove, then an added one with its path, Open and Remove.",
    },
    remove: {
      section: "extensions",
      steps: [shown, { selector: `${CLOCK} [data-helper-app-action="remove"]`, action: "click" }],
      note: "Remove asks under the row: keep the data the helper saved in cmux, delete it, or cancel.",
    },
  },
});
