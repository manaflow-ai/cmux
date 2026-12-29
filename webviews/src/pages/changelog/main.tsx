// Boots the changelog page (`cmux-page://cmux.changelog/`). In the app the host installs the
// `cmuxPage` bridge; in the browser dev loop (`/changelog/?mock`) the mock provider stands in.
import "../shared/desktop";
import "../shared/transientMaterial";
import { createRoot } from "react-dom/client";
import { createPageClient, type PageClient } from "../shared/pageClient";
import { createStrings } from "../shared/i18n";
import { holdFirstPaint } from "../shared/paintGate";
import { languageDirection, UiProvider } from "../../ui/UiProvider";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import table from "./generated/strings.json";
import { ChangelogPage } from "./ChangelogPage";
import { routeChipHost } from "./ChangePullRequest";
import { MockChangelogProvider } from "./mockProvider";
import {
  ChangelogStore,
  parseCompareMode,
  parseDesign,
  parseNewsLayout,
  parseSheetLayout,
  parseFocus,
  parseSheetLinks,
  parseSpan,
} from "./store";
import { mountUpdateSurface, parseSurface } from "./surface";
import "../shared/pageBase.css";
// The enlarged picture is a ui/Dialog, and a pull request's hover card a ui/Tooltip card with an
// Open in menu: this sheet places them (and the dialog's backdrop) over the page.
import "../../ui/ui.css";
import "./styles.css";

export function mountChangelogPage(root: HTMLElement, client: PageClient | null = defaultClient()): ChangelogStore {
  const store = new ChangelogStore(client);
  routeChipHost(client);
  let strings = createStrings(table);
  document.title = strings.t("changelog.page.title");
  const react = createRoot(root);
  const render = () =>
    react.render(
      // The pull request card's Open in menu follows the page's language direction (arrow keys, placement).
      <UiProvider container={root} dir={languageDirection(strings.language)}>
        <ChangelogPage
          store={store}
          strings={strings}
          design={parseDesign(location.hash)}
          news={parseNewsLayout(location.hash)}
          sheet={parseSheetLayout(location.hash)}
          prs={parseSheetLinks(location.hash)}
          compare={parseCompareMode(location.hash)}
          focus={parseFocus(location.hash)}
        />
      </UiProvider>,
    );
  render();
  let lastHash = location.hash;
  void store.start(parseSpan(lastHash));
  // The first frame shown is the final first screen, not "Loading…" (perceived speed).
  void holdFirstPaint(store.firstScreen());
  // The host moves an open page to a new update's span (`PageWebView.open(route:)`), and the
  // route carries the Debug Settings design and the change a click asked for (`area=`, `entry=`).
  const onHashChange = () => {
    lastHash = location.hash;
    render();
    void store.setSpan(parseSpan(lastHash));
  };
  const onLanguageChange = () => {
    const next = createStrings(table);
    if (next.language === strings.language) return;
    strings = next;
    document.title = strings.t("changelog.page.title");
    render();
  };
  const view = globalThis.document?.defaultView;
  let attached = false;
  const attach = () => {
    if (attached) return;
    attached = true;
    window.addEventListener("hashchange", onHashChange);
    view?.addEventListener("languagechange", onLanguageChange);
  };
  const detach = () => {
    if (!attached) return;
    attached = false;
    window.removeEventListener("hashchange", onHashChange);
    view?.removeEventListener("languagechange", onLanguageChange);
  };
  onPageVisibilityChange((hidden) => {
    if (hidden) {
      detach();
      return;
    }
    attach();
    let needsRender = false;
    const nextStrings = createStrings(table);
    if (nextStrings.language !== strings.language) {
      strings = nextStrings;
      document.title = strings.t("changelog.page.title");
      needsRender = true;
    }
    const nextHash = location.hash;
    const hashChanged = nextHash !== lastHash;
    if (hashChanged) {
      lastHash = nextHash;
      needsRender = true;
    }
    if (needsRender) render();
    if (hashChanged) void store.setSpan(parseSpan(nextHash));
  });
  if (!isPageHidden()) attach();
  return store;
}

function defaultClient(): PageClient | null {
  const mock = new URLSearchParams(location.search).has("mock");
  return createPageClient(mock ? () => new MockChangelogProvider() : undefined);
}

const root = document.getElementById("root");
if (root && document.documentElement.dataset.cmuxPage === "changelog") {
  // The sidebar's update surfaces open this bundle on `#/surface/<kind>` (surface.tsx).
  const surface = parseSurface(location.hash);
  if (surface) mountUpdateSurface(root, surface, defaultClient());
  else mountChangelogPage(root);
}
