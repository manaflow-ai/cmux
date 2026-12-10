import type { BrowserTabKind } from "./interactive-data";
import type { BrowserStop, PaneTab } from "./pane-tree";

/** The pages the preview browser can show, by the address that opens them. */
const KNOWN_PAGES: { match: RegExp; page: BrowserTabKind }[] = [
  { match: /^(x|twitter)\.com(\/home)?$/, page: "x-home" },
  { match: /^github\.com\/manaflow-ai\/cmux\/pull\/418(\/.*)?$/, page: "github-pr" },
  { match: /^github\.com\/manaflow-ai\/cmux\/pulls$/, page: "localhost" },
];

function normalizeAddress(input: string) {
  return input
    .trim()
    .toLowerCase()
    .replace(/^[a-z]+:\/\//, "")
    .replace(/^www\./, "")
    .replace(/\/+$/, "");
}

/** Where a typed address goes: a known page, or a card for any other site. */
export function resolveTypedAddress(input: string): BrowserStop {
  const address = normalizeAddress(input);
  const known = KNOWN_PAGES.find(({ match }) => match.test(address));
  if (known) return { browserTab: known.page };
  return { browserTab: "localhost", browserUrl: input.trim() };
}

const stopOf = (tab: PaneTab): BrowserStop => ({
  browserTab: tab.browserTab ?? "github-pr",
  browserUrl: tab.browserUrl,
});

const BROWSER_TITLE: Record<BrowserTabKind, string> = {
  "github-pr": "PR #418 · rate-limit",
  "x-home": "Home / X",
  localhost: "Pull requests",
};

function show(tab: PaneTab, stop: BrowserStop): PaneTab {
  return {
    ...tab,
    browserTab: stop.browserTab,
    browserUrl: stop.browserUrl,
    title: stop.browserUrl ? normalizeAddress(stop.browserUrl) : BROWSER_TITLE[stop.browserTab],
  };
}

/** Open a typed address in this browser tab, keeping where it was for Back. */
export function navigateBrowserTab(tab: PaneTab, input: string): PaneTab {
  return {
    ...show(tab, resolveTypedAddress(input)),
    browserBack: [...(tab.browserBack ?? []), stopOf(tab)],
    browserForward: [],
  };
}

/** The toolbar's Back and Forward. */
export function stepBrowserHistory(tab: PaneTab, direction: "back" | "forward"): PaneTab {
  const back = tab.browserBack ?? [];
  const forward = tab.browserForward ?? [];
  if (direction === "back") {
    const target = back[back.length - 1];
    if (!target) return tab;
    return { ...show(tab, target), browserBack: back.slice(0, -1), browserForward: [stopOf(tab), ...forward] };
  }
  const target = forward[0];
  if (!target) return tab;
  return { ...show(tab, target), browserBack: [...back, stopOf(tab)], browserForward: forward.slice(1) };
}
