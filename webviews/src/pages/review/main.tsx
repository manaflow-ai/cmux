// Boots the Review inbox page (`cmux-page://cmux.review/`). In the app the host installs the
// `cmuxPage` bridge; in the browser dev loop (`/review/?mock`) the mock provider stands in. The page
// URL's `?prs=1,2,3` (and `repo`, `base`) narrow the inbox to those pull requests.
import "../shared/desktop";
import { createRoot } from "react-dom/client";
import { createPageClient, type PageClient } from "../shared/pageClient";
import { createStrings } from "../shared/i18n";
import table from "./generated/strings.json";
import { ReviewPage } from "./ReviewPage";
import { MockReviewProvider } from "./mockProvider";
import { ReviewStore, queryFrom } from "./store";
import "../shared/pageBase.css";
import "./styles.css";

export function mountReviewPage(root: HTMLElement, client: PageClient | null = defaultClient()): ReviewStore {
  const store = new ReviewStore(client, queryFrom(location.search));
  const strings = createStrings(table);
  document.documentElement.lang = strings.language;
  document.title = strings.t("review.page.title");
  createRoot(root).render(<ReviewPage store={store} strings={strings} />);
  void store.start();
  // Coming back to the tab reads the inbox again: pull requests moved meanwhile.
  document.addEventListener("visibilitychange", () => {
    if (document.visibilityState === "visible") void store.start();
  });
  return store;
}

function defaultClient(): PageClient | null {
  const mock = new URLSearchParams(location.search).has("mock");
  return createPageClient(mock ? () => new MockReviewProvider() : undefined);
}

const root = document.getElementById("root");
if (root && document.documentElement.dataset.cmuxPage === "review") mountReviewPage(root);
