// Boots the History page. In the app the host installs the `cmuxPage` bridge (pageClient.ts); in
// the browser dev loop (`/history/?mock`) the in-memory mock provider stands in for the daemon.
// DESKTOP-FEEL (R139): the shared desktop layer loads first.
import "../shared/desktop";
import "../shared/transientMaterial";
import { createRoot } from "react-dom/client";
import { createPageClient, PARKED_NAME, type PageClient } from "../shared/pageClient";
import { holdPaintUntil } from "../shared/paintGate";
import { renderLocalized } from "../shared/localizedRoot";
import { subscribePageStreams } from "../shared/pageStreams";
import table from "./generated/strings.json";
import { HistoryPage } from "./HistoryPage";
import { MockHistoryProvider } from "./mockProvider";
import { HistoryStore } from "./store";
import { UiProvider, languageDirection } from "../../ui/UiProvider";
import "../shared/pageBase.css";
import "./styles.css";
import { appPopupHost } from "../shared/pagePopupHost";

export function mountHistoryPage(root: HTMLElement, client: PageClient | null = defaultClient()): HistoryStore {
  const store = new HistoryStore(client, {
    writeClipboard: (text) => navigator.clipboard.writeText(text),
  });
  // The app's key dispatcher sends page commands (Cmd-F is `find`); the page never reads chords.
  if (client) {
    void subscribePageStreams(client, {
      onCommand: ({ command, text }) => {
        if (command === "reset") {
          store.setText("");
          store.setFilter("all");
        }
        if (command !== "find" && command !== "focusSearch") return;
        if (typeof text === "string") store.setText(text);
        document.querySelector<HTMLInputElement>(".history-search")?.focus();
      },
    });
  }
  renderLocalized(
    createRoot(root),
    table,
    (strings) => (
      <UiProvider container={root} popupHost={appPopupHost(client)} dir={languageDirection(strings.language)}>
        <HistoryPage store={store} strings={strings} />
      </UiProvider>
    ),
    (strings) => strings.t("page.title"),
  );
  return store;
}

function defaultClient(): PageClient | null {
  const mock = new URLSearchParams(location.search).has("mock");
  return createPageClient(mock ? () => new MockHistoryProvider() : undefined);
}

const root = document.getElementById("root");
if (root && document.documentElement.dataset.cmuxPage === "history") {
  const store = mountHistoryPage(root);
  holdPaintUntil(() => store.start(), (globalThis as Record<string, unknown>)[PARKED_NAME] === true);
}
