// Browser navigation is a view of the existing chat route. Resolution and authorization stay
// with acpmux; a link never supplies a transport endpoint or a device credential.
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import { cmuxLinkTarget } from "../acpmux/conversation/cmuxLinks";

export type BrowserChatRoute = { session: string; message?: string; turn?: string };

const SESSION = /^(?!\.+$)[A-Za-z0-9._:-]{1,256}$/;
const PEER_SESSION = /^[A-Za-z0-9][A-Za-z0-9._-]{0,63}\/(?!\.+$)[A-Za-z0-9._:-]{1,256}$/;
const ROW = /^(?!\.+$)[A-Za-z0-9._-]{1,200}$/;
const MACHINE = /^machine_[0-9a-f]{32}$/;
const AMP_ENTITY_RE = /&amp;/g;
const APP_PATH_RE = /^\/app\/?$/;

function decodeAmp(value: string): string {
  return value.includes("&amp;") ? value.replace(AMP_ENTITY_RE, "&") : value;
}

function single(params: URLSearchParams, key: string): string | undefined {
  const values = params.getAll(key);
  return values.length === 1 ? values[0] : undefined;
}

function row(params: URLSearchParams, key: string): string | undefined {
  const value = single(params, key);
  return value && ROW.test(value) ? value : undefined;
}

function sessionRoute(value: string): BrowserChatRoute | undefined {
  if (SESSION.test(value) || PEER_SESSION.test(value)) return { session: value };
  const target = cmuxLinkTarget(value);
  if (target?.kind === "session") {
    const out: BrowserChatRoute = { session: target.session };
    if (target.turn) out.turn = target.turn;
    return out;
  }
  if (target?.kind !== "agent") return undefined;

  // Rebuild from the shared parser's routing fields. Do not copy unknown query parameters or
  // fragments (notably the listener's launch token) to history, the resolver or another link.
  const params = new URLSearchParams();
  if (target.opaque) params.set("id", target.opaque);
  else if (target.harness && target.session) {
    params.set("harness", target.harness);
    params.set("session", target.session);
  } else if (target.session) {
    // The resolver accepts a harness-free link by its session id, as sessionRefs.agentRef does.
    const query = new URL(decodeAmp(value)).searchParams;
    const message = row(query, "message");
    const out: BrowserChatRoute = { session: target.session };
    if (message) out.message = message;
    return out;
  } else return undefined;
  if (target.host) params.set("host", target.host);
  if (target.name) params.set("name", target.name);
  const query = new URL(decodeAmp(value)).searchParams;
  const machine = single(query, "machine");
  if (machine && MACHINE.test(machine)) params.set("machine", machine);
  const message = row(query, "message");
  const out: BrowserChatRoute = { session: `https://cmux.com/deeplink/agent?${params}` };
  if (message) out.message = message;
  return out;
}

/** A session key, native chat link, public agent link, or this listener's /app/ URL. */
export function browserChatRoute(href: string, baseURL: string): BrowserChatRoute | undefined {
  if (!href || href.length > 4096 || href.trim() !== href) return undefined;
  const direct = sessionRoute(href);
  if (direct) return direct;
  let url: URL;
  let base: URL;
  try {
    base = new URL(baseURL);
    url = href === baseURL ? base : new URL(href, base);
  } catch {
    return undefined;
  }
  if (url.origin !== base.origin || url.username || url.password || !APP_PATH_RE.test(url.pathname)) return undefined;
  const session = single(url.searchParams, "session");
  if (!session) return undefined;
  const route = sessionRoute(session);
  if (!route) return undefined;
  const message = row(url.searchParams, "message") ?? route.message;
  const turn = row(url.searchParams, "turn") ?? route.turn;
  const out: BrowserChatRoute = { session: route.session };
  if (message) out.message = message;
  if (turn) out.turn = turn;
  return out;
}

/** A shareable listener-relative URL, with routing fields only. */
export function browserChatHref(route: BrowserChatRoute): string {
  const params = new URLSearchParams({ session: route.session });
  if (route.message) params.set("message", route.message);
  if (route.turn) params.set("turn", route.turn);
  return `/app/?${params}`;
}

/** The shell's chat.select and link.open handlers share this navigation path. */
export function installBrowserNavigation(
  select: (route: BrowserChatRoute | undefined) => void,
  browser: Window = window,
): { navigate: (href: string) => boolean; dispose: () => void } {
  const doc = browser.document;
  let lastHref = browser.location.href;
  const read = () => {
    lastHref = browser.location.href;
    const route = browserChatRoute(lastHref, lastHref);
    // The shell has already consumed the launch token. Canonicalize the entry too, so going
    // Back never restores auth or transport fields from a pasted URL.
    if (route) browser.history.replaceState(null, "", browserChatHref(route));
    lastHref = browser.location.href;
    select(route);
  };
  const navigate = (href: string): boolean => {
    const route = browserChatRoute(href, browser.location.href);
    if (!route) return false;
    const next = browserChatHref(route);
    if (`${browser.location.pathname}${browser.location.search}` !== next || browser.location.hash)
      browser.history.pushState(null, "", next);
    lastHref = browser.location.href;
    select(route);
    return true;
  };
  const click = (event: MouseEvent) => {
    if (
      event.defaultPrevented ||
      event.button !== 0 ||
      event.metaKey ||
      event.ctrlKey ||
      event.shiftKey ||
      event.altKey
    )
      return;
    const path = event.composedPath();
    let anchor: HTMLAnchorElement | undefined;
    for (let i = 0; i < path.length; i += 1) {
      const node = path[i];
      if (node instanceof Element && node.matches("a[href]")) {
        anchor = node as HTMLAnchorElement;
        break;
      }
    }
    if (!anchor || anchor.hasAttribute("download") || (anchor.target && anchor.target !== "_self")) return;
    if (!navigate(anchor.href)) return;
    event.preventDefault();
    event.stopPropagation();
  };
  let attached = false;
  const attach = () => {
    if (attached) return;
    browser.addEventListener("popstate", read);
    doc.addEventListener("click", click, true);
    attached = true;
  };
  const detach = () => {
    if (!attached) return;
    browser.removeEventListener("popstate", read);
    doc.removeEventListener("click", click, true);
    attached = false;
  };
  if (!isPageHidden(doc)) attach();
  const stopVisibility = onPageVisibilityChange((hidden) => {
    if (hidden) {
      detach();
    } else {
      attach();
      if (browser.location.href !== lastHref) read();
    }
  }, doc);
  read();
  return {
    navigate,
    dispose: () => {
      stopVisibility();
      detach();
    },
  };
}
