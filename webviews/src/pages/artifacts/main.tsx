// Boots the Artifacts page (`cmux-page://cmux.artifacts/`). In the app the host installs the
// `cmuxPage` bridge; in the browser dev loop (`/artifacts/?mock`) the mock provider stands in.
import "../shared/desktop";
import { createRoot } from "react-dom/client";
import { createPageClient, type PageClient } from "../shared/pageClient";
import { holdFirstPaint } from "../shared/paintGate";
import { renderLocalized } from "../shared/localizedRoot";
import { subscribePageVisibilityWake } from "../../ui/pageVisibilityWake";
import { isPageHidden } from "../../ui/visibleInterval";
import table from "./generated/strings.json";
import { ArtifactsPage } from "./ArtifactsPage";
import { MockArtifactsProvider } from "./mockProvider";
import { ArtifactsStore } from "./store";
import "../shared/pageBase.css";
import "./styles.css";

export function mountArtifactsPage(
  root: HTMLElement,
  client: PageClient | null = defaultClient(),
  options?: { holdPaint?: boolean },
): ArtifactsStore {
  const store = new ArtifactsStore(client);
  renderLocalized(
    createRoot(root),
    table,
    (strings) => <ArtifactsPage store={store} strings={strings} />,
    (strings) => strings.t("artifacts.page.title"),
  );
  const started = store.start();
  if (options?.holdPaint) void holdFirstPaint(started);
  // Coming back to the tab reads the tree again: agents kept saving meanwhile.
  subscribePageVisibilityWake(() => {
    if (!isPageHidden(document)) void store.start();
  });
  return store;
}

function defaultClient(): PageClient | null {
  const mock = new URLSearchParams(location.search).has("mock");
  return createPageClient(mock ? () => new MockArtifactsProvider() : undefined);
}

const root = document.getElementById("root");
if (root && document.documentElement.dataset.cmuxPage === "artifacts") {
  mountArtifactsPage(root, defaultClient(), { holdPaint: true });
}
