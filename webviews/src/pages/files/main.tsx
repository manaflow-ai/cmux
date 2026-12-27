// Boots the Files page (`cmux-page://cmux.files/`, cx-p4rt). In the app the host installs the
// `cmuxPage` bridge; in the browser dev loop (`/files/?mock`) the mock provider stands in.
import "../shared/desktop";
import { createRoot } from "react-dom/client";
import { createPageClient, type PageClient } from "../shared/pageClient";
import { holdFirstPaint } from "../shared/paintGate";
import { createStrings } from "../shared/i18n";
import { TooltipProvider } from "../../ui/Tooltip";
import { observeRootAttributes } from "../../ui/rootAttributeObserver";
import { PAGE_HIDDEN_ATTRIBUTE } from "../../ui/spinnerClock";
import { isPageHidden } from "../../ui/visibleInterval";
import table from "./generated/strings.json";
import { FilesPage } from "./FilesPage";
import { MockFilesProvider } from "./mockProvider";
import { FilesStore } from "./store";
import "../shared/pageBase.css";
import "./styles.css";

export function mountFilesPage(
  root: HTMLElement,
  client: PageClient | null = defaultClient(),
  options?: { holdPaint?: boolean },
): FilesStore {
  const store = new FilesStore(client, (text) => navigator.clipboard.writeText(text));
  const strings = createStrings(table);
  document.documentElement.lang = strings.language;
  document.title = strings.t("files.page.title");
  // The page's tooltips wait the app's hover delay and share its warm group, as title tooltips did.
  createRoot(root).render(
    <TooltipProvider>
      <FilesPage store={store} strings={strings} />
    </TooltipProvider>,
  );
  const started = store.start();
  if (options?.holdPaint) void holdFirstPaint(started);
  // Coming back to the tab lists the open folders again: an agent may have changed them.
  const wake = () => {
    if (!isPageHidden(document)) void store.refresh();
  };
  document.addEventListener("visibilitychange", wake);
  observeRootAttributes(document, [PAGE_HIDDEN_ATTRIBUTE], wake);
  return store;
}

function defaultClient(): PageClient | null {
  const mock = new URLSearchParams(location.search).has("mock");
  return createPageClient(mock ? () => new MockFilesProvider() : undefined);
}

const root = document.getElementById("root");
if (root && document.documentElement.dataset.cmuxPage === "files") {
  mountFilesPage(root, defaultClient(), { holdPaint: true });
}
