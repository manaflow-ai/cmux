// l10n-allow-file: gallery fixtures (synthetic profile names), not shipped UI.
import { settingsPageEntry } from "../../gallery/format";

const profiles = [
  {
    id: "default",
    name: "Default",
    color: null,
    icon: null,
    is_default: true,
    is_new_tab_default: false,
    source: null,
  },
  {
    id: "p-agents",
    name: "Agents",
    color: "blue",
    icon: null,
    is_default: false,
    is_new_tab_default: true,
    source: null,
  },
  {
    id: "p-work",
    name: "Work",
    color: "green",
    icon: "💼",
    is_default: false,
    is_new_tab_default: false,
    source: null,
  },
  {
    id: "p-3",
    name: "Profile 3",
    color: "purple",
    icon: null,
    is_default: false,
    is_new_tab_default: false,
    source: null,
  },
];

export default settingsPageEntry({
  id: "pages.settings-browser-profiles",
  title: "Settings browser profiles",
  area: "Settings",
  height: 900,
  covers: ["pages/settings/components/HostSections.tsx"],
  variants: {
    rows: {
      section: "browser",
      note: "Each row has a chevron; the Default badge marks the profile new tabs open in (here Agents, not the built-in Default).",
      host: { browser_profiles: profiles },
    },
    "work-open": {
      section: "browser",
      note: "A profile's editor: an Icon field with a placeholder and Choose…, then Set as Default, Manage Extensions and Delete, wrapping in a narrow window.",
      host: { browser_profiles: profiles },
      steps: [{ selector: '[data-profile="p-work"] .host-toggle', action: "click" }],
    },
  },
});
