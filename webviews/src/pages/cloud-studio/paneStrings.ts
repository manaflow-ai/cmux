// The chat's rows, composer and menus are the agent pane's, and read their strings from the pane's
// table (agent-session/acpmux/i18n.ts). This page installs only their keys (generated/pane-strings.json,
// scripts/pages/gen-strings.mjs `cloud-studio-pane`). As shipped (build-pages-web.sh
// SPLIT_PANE_STRINGS), the head's pane-locales/<locale>.js scripts have already installed English and
// the app's language; the gallery, the dev server and a page whose locale script failed load the lot.
import { paneLanguage, setPaneLanguage } from "../../agent-session/acpmux/i18n";

export async function ensurePaneStrings(): Promise<void> {
  if (!globalThis.__cmuxPaneStrings?.en) {
    const table = (await import("./generated/pane-strings.json")).default;
    globalThis.__cmuxPaneStrings = { ...table, ...globalThis.__cmuxPaneStrings };
  }
  setPaneLanguage(paneLanguage());
}
