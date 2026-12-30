// Hash-history routes: `#/settings/<section>?focus=<key>`. Navigation goes through the
// router's history (push, back, forward), so Cmd-[ / Cmd-] walk the page history.
import {
  createBrowserHistory,
  createRootRouteWithContext,
  createRoute,
  createRouter,
  type AnyRouter,
  type RouteComponent,
  type RouterHistory,
  redirect,
} from "@tanstack/react-router";
import type { QueryClient } from "@tanstack/react-query";
import { ensureSection, routeSection } from "./sectionQueries";
import type { SettingsStore } from "./store";
import { routeFocus } from "./legacyLinks";

/** What every route's loader reads from: the page's query cache and its store. */
export type SettingsRouterContext = { queryClient: QueryClient; store: SettingsStore };
export const CLOUD_MODELS_FOCUS = "card.cloudModels";
export const CLOUD_MODELS_ADD_FOCUS = "cloudModels.add";
export const MODELS_ADD_FOCUS = "models.add";

/** The route's search: the focused key, the workspace Change Background… came from, the sidebar
 * search's text (`q`). `changed=1` is the removed Changed filter's: an old link keeps it, and the page
 * ignores it. An old Personalization link's `part` becomes its focus (legacyLinks.ts). Plain `?a=b`
 * pairs, never JSON. */
export type SettingsSearch = {
  focus?: string;
  workspace?: string;
  q?: string;
  changed?: true;
  provider?: string;
  machine?: string;
  machineName?: string;
  environment?: string;
  recoverySession?: string;
  /** `cmux://slack/connected` hints to re-read the connection. */
  slack?: "connect" | "connected";
  open?: string;
  fromSend?: true;
};

const MACHINE_ID_RE = /^[A-Za-z0-9_-]{1,128}$/;
const ENV_ID_RE = /^(?:env|denv)_[a-f0-9]{24}$/i;
const RECOVERY_SESSION_RE = /^[A-Za-z0-9_.:@-]{1,128}$/;

function searchText(value: unknown): string | undefined {
  return value === undefined || value === null || value === "" ? undefined : String(value);
}

export function validateSettingsSearch(raw: Record<string, unknown>): SettingsSearch {
  const out: SettingsSearch = {};
  const focus = searchText(raw.focus);
  const workspace = searchText(raw.workspace);
  const q = searchText(raw.q);
  const part = searchText(raw.part);
  const provider = searchText(raw.provider);
  const open = searchText(raw.open);
  if (focus) out.focus = focus;
  // `?part=` was Personalization's (#/settings/personalization?part=background): its focus now.
  else if (part) out.focus = `personalization.${part}`;
  if (workspace) out.workspace = workspace;
  if (q) out.q = q;
  if (provider) out.provider = provider;
  if (typeof raw.machine === "string" && MACHINE_ID_RE.test(raw.machine)) out.machine = raw.machine;
  if (typeof raw.environment === "string" && ENV_ID_RE.test(raw.environment)) {
    out.environment = raw.environment;
  }
  if (typeof raw.recoverySession === "string" && RECOVERY_SESSION_RE.test(raw.recoverySession)) {
    out.recoverySession = raw.recoverySession;
  }
  if (typeof raw.machineName === "string" && raw.machineName.length <= 128) {
    const trimmedName = raw.machineName.trim();
    if (trimmedName) out.machineName = trimmedName;
  }
  if (open) out.open = open;
  if (raw.fromSend === true || raw.fromSend === "1") out.fromSend = true;
  if ((raw.slack === "connect" || raw.slack === "connected") && open) {
    out.slack = raw.slack;
    out.open = open;
  }
  if (raw.changed === true || raw.changed === "1" || raw.changed === 1) out.changed = true;
  return out;
}

/** `?focus=a.b&q=x` as plain pairs (host links and sectionHref write them so). */
export function parseSettingsSearch(search: string): Record<string, unknown> {
  const out: Record<string, unknown> = {};
  if (!search || search === "?") return out;
  const params = new URLSearchParams(search.charCodeAt(0) === 63 /* ? */ ? search.slice(1) : search);
  for (const [key, value] of params) out[key] = value;
  return out;
}

export function stringifySettingsSearch(search: Record<string, unknown>): string {
  const query = new URLSearchParams();
  for (const key in search) {
    if (!Object.prototype.hasOwnProperty.call(search, key)) continue;
    const value = search[key];
    if (value === undefined || value === null || value === "" || value === false) continue;
    query.set(key, value === true ? "1" : String(value));
  }
  const text = query.toString();
  return text ? `?${text}` : "";
}

/** Compatibility for links that opened Cloud setup through the Models category. */
function legacyModelSetup(section: string | undefined, search: SettingsSearch): SettingsSearch | undefined {
  const { focus, provider } = search;
  if (provider === "ollama" || provider === "lm-studio") return undefined;
  const target = focus === "cloud.claude" ? "claude" : focus === "cloud.chatgpt" ? "chatgpt" : undefined;
  if (focus === "cloud.apiKey" && !provider) return { ...search, focus: CLOUD_MODELS_ADD_FOCUS };
  if (
    (section === "models" && provider && !focus) ||
    focus === "cloud.claude" ||
    focus === "cloud.chatgpt" ||
    focus === "cloud.apiKey" ||
    (section === "cloud" && provider && !focus)
  ) {
    return { ...search, focus: CLOUD_MODELS_FOCUS, provider: provider ?? target };
  }
}

/**
 * The page's router. The root route is the window (`layout`: the sidebar and the content column);
 * each section is a route whose loader ensures the host reads its cards draw from
 * (sectionQueries.ts). Links preload on intent (hover or keyboard focus), and the loader always
 * runs (the query cache, not the router, decides what is fresh), so a click on a hovered section
 * draws it complete in its first frame. While a slow read is out the previous section stays; after
 * `defaultPendingMs` the new section draws with what it has (`section` as the pending component).
 */
export function createSettingsRouter(
  options: { layout: RouteComponent; section: RouteComponent; context: SettingsRouterContext },
  history?: RouterHistory,
): AnyRouter {
  const rootRoute = createRootRouteWithContext<SettingsRouterContext>()({
    component: options.layout,
    notFoundComponent: () => null,
    validateSearch: validateSettingsSearch,
  });
  const sectionRoute = (path: "/" | "/settings" | "/settings/$section") =>
    createRoute({
      getParentRoute: () => rootRoute,
      path,
      beforeLoad: ({ params, search }) => {
        const section = (params as { section?: string }).section;
        const settingsSearch = search as SettingsSearch;
        if (
          section === "models" &&
          !settingsSearch.focus &&
          (settingsSearch.provider === "ollama" || settingsSearch.provider === "lm-studio")
        ) {
          throw redirect({
            href:
              "/settings/models" +
              stringifySettingsSearch({
                ...settingsSearch,
                provider: undefined,
                focus: MODELS_ADD_FOCUS + "." + settingsSearch.provider,
              }),
            replace: true,
          });
        }
        const setup = legacyModelSetup(section, settingsSearch);
        if (setup) {
          const search = stringifySettingsSearch({ ...setup, open: setup.open ?? crypto.randomUUID() });
          throw redirect({ href: "/settings/cloud" + search, replace: true });
        }
      },
      // The focused key picks the section (a key's home), so it is a loader dependency; the
      // search text and the workspace are not.
      loaderDeps: ({ search }) => ({ focus: (search as SettingsSearch).focus }),
      loader: ({ context, params, deps }) =>
        ensureSection(
          context.queryClient,
          context.store,
          routeSection((params as { section?: string }).section, deps.focus),
        ),
      component: options.section,
      pendingComponent: options.section,
    });
  const routeTree = rootRoute.addChildren([
    sectionRoute("/"),
    sectionRoute("/settings"),
    sectionRoute("/settings/$section"),
  ]);
  return createRouter({
    history: history ?? createFragmentHistory(),
    routeTree,
    context: options.context,
    parseSearch: parseSettingsSearch,
    stringifySearch: stringifySettingsSearch,
    // Hover or keyboard focus on a link reads its section ahead of the click.
    defaultPreload: "intent",
    // The query cache owns freshness: every preload and navigation runs the loader, whose
    // ensureQueryData answers from the cache when it can.
    defaultPreloadStaleTime: 0,
    // A section whose read is slow shows after a short wait with what it has, and never holds
    // a pending state longer than it takes.
    defaultPendingMs: 150,
    defaultPendingMinMs: 0,
    defaultStructuralSharing: true,
  }) as unknown as AnyRouter;
}

/**
 * Browser history over the URL fragment alone: the route (`#/settings/<section>?focus=<key>`)
 * is the whole fragment, and the page's own query string is never part of it. TanStack's hash
 * history adds `location.search` to the route, so a host page with a query (the gallery stage's
 * `frame.html?entry=...`) turned `?focus=<key>` into `<key>?entry=...` and no row matched.
 */
export function createFragmentHistory(win: Window = window): RouterHistory {
  return createBrowserHistory({
    window: win,
    parseLocation: () => fragmentLocation(win.location.hash, win.history.state),
    createHref: (href) => `${win.location.pathname}${win.location.search}#${href}`,
  });
}

type FragmentLocation = RouterHistory["location"];

/** The route of a URL fragment (`#/settings/a?focus=b`), as TanStack's location. */
export function fragmentLocation(fragment: string, state: unknown): FragmentLocation {
  const href = (fragment.charCodeAt(0) === 35 ? fragment.slice(1) : fragment) || "/";
  const searchAt = href.indexOf("?");
  const key = Math.random().toString(36).slice(2, 9);
  return {
    href,
    pathname: searchAt === -1 ? href : href.slice(0, searchAt),
    search: searchAt === -1 ? "" : href.slice(searchAt),
    hash: "",
    state: (state as FragmentLocation["state"] | null) ?? { __TSR_index: 0, key, __TSR_key: key },
  } as FragmentLocation;
}

/** An old Personalization link's `?part=` as the focus it meant (legacyLinks.ts). */
const legacyFocus = (part: string | null) => (part ? `personalization.${part}` : null);

/** `workspace` is the workspace Change Background… came from (the picker's This Workspace). */
export type SettingsLocation = {
  section: string;
  focus: string | null;
  workspace: string | null;
  /** The sidebar search's text; empty when not searching. */
  query: string;
};

/**
 * The category and focused key of a router href such as `/settings/appearance?focus=a.b`. The path
 * names a category or a schema section (old links and `app settings <section>`); a focused key
 * opens the category that holds its row.
 */
const SETTINGS_SECTION_RE = /^\/settings\/([^/]+)/;

function isFastRelativeSettingsHref(href: string): boolean {
  const len = href.length;
  if (len === 0 || href.charCodeAt(0) !== 47 || href.charCodeAt(len - 1) <= 32) return false;
  if (len > 1 && href.charCodeAt(1) === 47) return false;
  let inPath = true;
  for (let i = 0; i < len; i += 1) {
    const c = href.charCodeAt(i);
    if (c < 32 || c === 92) return false;
    if (inPath) {
      if (c === 63 || c === 35) {
        inPath = false;
      } else if (c === 37) {
        return false;
      } else if (c === 47 && i + 1 < len && href.charCodeAt(i + 1) === 46) {
        return false;
      }
    }
  }
  return true;
}

export function parseLocation(href: string): SettingsLocation {
  let pathname: string;
  let searchParams: URLSearchParams | null = null;
  if (isFastRelativeSettingsHref(href)) {
    const hashAt = href.indexOf("#");
    const clean = hashAt === -1 ? href : href.slice(0, hashAt);
    const qAt = clean.indexOf("?");
    if (qAt === -1) {
      pathname = clean;
    } else {
      pathname = clean.slice(0, qAt);
      const queryStr = clean.slice(qAt + 1);
      if (queryStr) searchParams = new URLSearchParams(queryStr);
    }
  } else {
    const url = new URL(href, "settings://page");
    pathname = url.pathname;
    if (url.search.length > 1) searchParams = url.searchParams;
  }
  const match = SETTINGS_SECTION_RE.exec(pathname);
  // The host can open an old or malformed deep link while Settings prepares its first screen.
  // An invalid percent escape is an unknown category, like any other unknown section ID.
  let requestedSection: string | undefined;
  if (match) {
    const rawSection = match[1]!;
    if (!rawSection.includes("%")) {
      requestedSection = rawSection;
    } else {
      try {
        requestedSection = decodeURIComponent(rawSection);
      } catch (error) {
        if (!(error instanceof URIError)) throw error;
      }
    }
  }
  let focus: string | null = null;
  let part: string | null = null;
  let workspace: string | null = null;
  let query: string | null = null;
  let legacy: SettingsSearch | undefined;
  if (searchParams) {
    const rawSearch: Record<string, unknown> = {};
    for (const [key, value] of searchParams) {
      rawSearch[key] = value;
      if (key === "focus" && focus === null) focus = value;
      else if (key === "part" && part === null) part = value;
      else if (key === "workspace" && workspace === null) workspace = value;
      else if (key === "q" && query === null) query = value;
    }
    legacy = legacyModelSetup(requestedSection, validateSettingsSearch(rawSearch));
  }
  const effectiveFocus = focus ?? legacyFocus(part);
  const section = legacy ? "cloud" : routeSection(requestedSection, effectiveFocus);
  return {
    section,
    focus: legacy ? (legacy.focus ?? null) : routeFocus(requestedSection, effectiveFocus),
    workspace,
    query: query ?? "",
  };
}

export function sectionHref(
  section: string,
  focus?: string | null,
  workspace?: string | null,
  options?: { query?: string },
): string {
  const query = new URLSearchParams();
  if (focus) query.set("focus", focus);
  if (workspace) query.set("workspace", workspace);
  if (options?.query) query.set("q", options.query);
  const search = query.toString();
  return `/settings/${encodeURIComponent(section)}${search ? `?${search}` : ""}`;
}
