// Boots the Stats page (`cmux-page://cmux.stats/`, hq#1920). In the app the host installs the
// `cmuxPage` bridge; in the browser dev loop (`/stats/?mock`) the mock provider stands in.
import "../shared/desktop";
import "../shared/transientMaterial";
import { createRoot } from "react-dom/client";
import { observeRootAttributes } from "../../ui/rootAttributeObserver";
import { PAGE_HIDDEN_ATTRIBUTE } from "../../ui/spinnerClock";
import { isPageHidden } from "../../ui/visibleInterval";
import { createPageClient, type PageClient } from "../shared/pageClient";
import { holdFirstPaint } from "../shared/paintGate";
import { renderLocalized } from "../shared/localizedRoot";
import table from "./generated/strings.json";
import { MockStatsProvider } from "./mockProvider";
import { StatsPage } from "./StatsPage";
import { StatsStore } from "./store";
import "../shared/pageBase.css";
import "./styles.css";

export function mountStatsPage(
  root: HTMLElement,
  client: PageClient | null = defaultClient(),
  options?: { holdPaint?: boolean },
): StatsStore {
  const store = new StatsStore(client);
  renderLocalized(
    createRoot(root),
    table,
    (strings) => <StatsPage store={store} strings={strings} />,
    (strings) => strings.t("stats.page.title"),
  );
  const started = store.start();
  if (options?.holdPaint) void holdFirstPaint(started);
  // Coming back to the tab reads the logs again: agents kept working meanwhile.
  const wake = () => {
    if (!isPageHidden(document)) void store.refresh();
  };
  document.addEventListener("visibilitychange", wake);
  observeRootAttributes(document, [PAGE_HIDDEN_ATTRIBUTE], wake);
  return store;
}

function defaultClient(): PageClient | null {
  const mock = new URLSearchParams(location.search).has("mock");
  return createPageClient(mock ? () => new MockStatsProvider() : undefined);
}

const root = document.getElementById("root");
if (root && document.documentElement.dataset.cmuxPage === "stats") {
  mountStatsPage(root, defaultClient(), { holdPaint: true });
}
