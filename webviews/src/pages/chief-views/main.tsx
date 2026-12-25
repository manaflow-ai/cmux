// Boots the Chief view gallery (`cmux-page://cmux.chief-views/`), the page the "Chief Views"
// action opens beside the Chief in Home. In the app the host installs the `cmuxPage` bridge; in the
// browser dev loop (`/chief-views/?mock`) the mock provider stands in. Agents arrive on the app's
// stream; Fleet and Landing read when a shown view needs them and on Refresh.
import "../shared/desktop";
import { createRoot } from "react-dom/client";
import { createPageClient, type PageClient } from "../shared/pageClient";
import { holdFirstPaint } from "../shared/paintGate";
import { renderLocalized } from "../shared/localizedRoot";
import table from "./generated/strings.json";
import { ChiefViewsPage } from "./ChiefViewsPage";
import { MockChiefViewsProvider } from "./mockProvider";
import { CHIEF_VIEWS } from "./registry";
import { ChiefViewsStore } from "./store";
import "../shared/pageBase.css";
import "../../ui/ui.css";
import "./styles.css";

export function mountChiefViewsPage(
  root: HTMLElement,
  client: PageClient | null = defaultClient(),
  options?: { holdPaint?: boolean },
): ChiefViewsStore {
  const store = new ChiefViewsStore(client, CHIEF_VIEWS);
  renderLocalized(
    createRoot(root),
    table,
    (strings) => <ChiefViewsPage store={store} strings={strings} />,
    (strings) => strings.t("chiefViews.page.title"),
  );
  const started = store.start();
  if (options?.holdPaint) void holdFirstPaint(started);
  return store;
}

function defaultClient(): PageClient | null {
  const mock = new URLSearchParams(location.search).has("mock");
  return createPageClient(mock ? () => new MockChiefViewsProvider() : undefined);
}

const root = document.getElementById("root");
if (root && document.documentElement.dataset.cmuxPage === "chief-views") {
  mountChiefViewsPage(root, defaultClient(), { holdPaint: true });
}
