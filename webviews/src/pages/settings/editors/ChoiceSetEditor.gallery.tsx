// l10n-allow-file: gallery fixtures, not shipped UI.
// Settings > Browser > Toolbar Buttons (`browser.toolbarButtons`, a choice_set row): one switch per
// toolbar button, each switch now putting its button on the toolbar (Leo 2026-12-07: "these buttons
// dont seem to work"; "i feel like it's also a bit weird to have some of those options actually").
// Three lists of switches were weighed; `five` shipped. The real editor; writes go to the row's value.
import { useState } from "react";
import { componentEntry } from "../../../gallery/format";
import { SettingsContext, type SettingsContextValue } from "../context";
import table from "../generated/strings.json";
import type { SchemaRow } from "../schema";
import { installCatalog, setLocale } from "../strings";
import { ChoiceSetEditor } from "./ChoiceSetEditor";

type Choice = { value: string; text: string };
type Props = { choices: Choice[]; value: string[] };

const choice = (value: string, text: string): Choice => ({ value, text });
const media = choice("media", "Media Controls");
const zoom = choice("zoom", "Zoom Level");
const favorites = choice("favorites", "Bookmarks");
const downloads = choice("downloads", "Downloads");
const designMode = choice("designMode", "Design Mode");
const theme = choice("theme", "Browser Theme");
const devTools = choice("devTools", "Developer Tools");
const profile = choice("profile", "Browser Profile");

function rowFor(choices: Choice[]): SchemaRow {
  return {
    key: "browser.toolbarButtons",
    path: ["browser", "toolbarButtons"],
    section: "browser",
    group: { text: "Toolbar", key: "settings.group.toolbar" },
    title: { text: "Toolbar Buttons", key: "settings.browser.toolbarButtons" },
    help: { text: "The rest are in the More menu.", key: "settings.browser.toolbarButtons.help" },
    summary: null,
    kind: "string_list",
    choices: choices.map((item) => ({
      value: item.value,
      title: { text: item.text, key: `settings.browser.toolbarButtons.${item.value}` },
    })),
    default: ["profile"],
    default_label: null,
    keywords: [],
    agent_settable: true,
    kept_on_reset_all: false,
    consumers: ["cmux-next"],
    page_hidden: false,
    validation: "portable",
    accepts: [],
    refuses: [],
  } as unknown as SchemaRow;
}

function ToolbarButtonsGallery({ choices, value: initial }: Props) {
  const [value, setValue] = useState<unknown>(initial);
  // The editor only writes through `store.set`; this row's value stands in for the store.
  const [context] = useState(
    () =>
      ({
        store: { set: async (_key: string, next: unknown) => setValue(next) },
        router: null,
      }) as unknown as SettingsContextValue,
  );
  return (
    <SettingsContext.Provider value={context}>
      <div className="row" style={{ padding: 16 }}>
        <span id="toolbar-buttons-label" className="row-title">
          Toolbar Buttons
        </span>
        <ChoiceSetEditor row={rowFor(choices)} value={value} disabled={false} labelId="toolbar-buttons-label" />
        <output data-testid="toolbar-buttons-value" style={{ display: "block", marginTop: 12 }}>
          {JSON.stringify(value)}
        </output>
      </div>
    </SettingsContext.Provider>
  );
}

export default componentEntry<Props>({
  id: "pages.settings.toolbar-buttons",
  title: "Browser toolbar buttons",
  area: "Settings",
  covers: ["pages/settings/editors/ChoiceSetEditor.tsx#ChoiceSetEditor"],
  load: async () => {
    installCatalog(table);
    setLocale(navigator.language);
    return ToolbarButtonsGallery;
  },
  styles: async () => {
    await import("../../shared/pageBase.css");
    await import("../page.css");
  },
  height: 420,
  variants: {
    five: {
      note: "Shipped. Five real toolbar actions, each switch keeping its button on the toolbar: Media Controls, Bookmarks, Downloads, Developer Tools, Browser Profile. Zoom shows by itself while a page is zoomed (Edge, Chrome); Design Mode is the omnibar's pointer and Browser Theme a More menu row.",
      props: { choices: [media, favorites, downloads, devTools, profile], value: ["media", "favorites", "profile"] },
    },
    eight: {
      note: "Every old switch kept, each now always showing its button. Rejected: Zoom Level pinned shows a constant 100 %, and Design Mode and Browser Theme are page modes with homes of their own (the omnibar, More), the options Leo called weird.",
      props: {
        choices: [media, zoom, favorites, downloads, designMode, theme, devTools, profile],
        value: ["media", "zoom", "favorites"],
      },
    },
    three: {
      note: "Only Bookmarks, Downloads and Developer Tools; the media hub shows by itself and the profile always. Rejected: the profile could no longer be hidden (Leo's own list hides it), and a pinned media hub is how a person keeps playback controls one press away.",
      props: { choices: [favorites, downloads, devTools], value: ["favorites"] },
    },
  },
});
