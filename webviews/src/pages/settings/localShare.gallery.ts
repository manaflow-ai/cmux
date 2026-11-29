// l10n-allow-file: gallery notes, not shipped UI.
// Settings > Cloud > Cloud Workspaces: AutoCloud's Share of This Mac (autocloud.localShare, 1-99%),
// the shared LocalShareSlider under Auto Places Chats in Cloud. Leo, 2026-11-29: "how much of your
// existing computer you want autocloud to be allowed to use? say like minimum 1%, maximum 99%?"
import { settingsPageEntry, type PageFixtureStep, type SettingsPageVariant } from "../../gallery/format";

const KEY = "autocloud.localShare";
const shown: PageFixtureStep = { selector: `[data-row-key="${KEY}"] input[type="range"]`, action: "wait" };
const variant = (values: Record<string, unknown>, note: string): SettingsPageVariant => ({
  section: "cloud",
  focus: KEY,
  options: { values },
  steps: [shown],
  note,
});

export default settingsPageEntry({
  id: "pages.settings-autocloud-share",
  title: "Settings AutoCloud share of this Mac",
  area: "Settings",
  height: 760,
  widths: { narrow: 480, normal: 1000, wide: 1440 },
  covers: [
    "agent-session/acpmux/hybrid/LocalShareSlider.tsx",
    "agent-session/acpmux/hybrid/localShareSlider.css",
    "pages/settings/editors/LocalShareEditor.tsx",
    "pages/settings/rowGates.ts",
  ],
  anchors: [{ selector: `[data-row-key="${KEY}"]` }],
  variants: {
    "autocloud-off": variant(
      { "cloud.autoCloud": false },
      "AutoCloud off (the default): the slider sits on 50% dimmed and does nothing until Auto Places Chats in Cloud is on.",
    ),
    "autocloud-on-default": variant(
      { "cloud.autoCloud": true },
      "AutoCloud on, share unset: the thumb on 50%, half of this Mac for AutoCloud's chats, the rest on Cloud machines.",
    ),
    "autocloud-on-low": variant(
      { "cloud.autoCloud": true, [KEY]: 5 },
      "AutoCloud on at 5%: nearly all of AutoCloud's work goes to Cloud machines.",
    ),
    "autocloud-on-high": variant(
      { "cloud.autoCloud": true, [KEY]: 99 },
      "AutoCloud on at the 99% cap: AutoCloud may use almost all of this Mac before it starts Cloud machines.",
    ),
  },
});
