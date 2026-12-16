/**
 * cmux NEXT's copy of the site lives under /next until cmux NEXT ships.
 *
 * Launch is one line: set `nextEditionLaunched` to true. Then cmux.com itself serves cmux NEXT's
 * home page, and classic cmux's home page moves to /classic. Every other URL keeps serving what it
 * serves today, so shipped classic apps keep working unchanged: /docs, /pricing, /dashboard,
 * sign-in, the API and the update feeds stay classic cmux's. cmux NEXT's other pages keep their
 * /next URLs (/next/docs, /next/pricing); any other /next/<path> redirects to <path>.
 *
 * Before launch, every path under /next answers: the pages with a cmux NEXT
 * copy serve that copy, and any other /next/<path> serves the shared page at
 * <path> under the /next URL. Every /next response is kept out of search
 * results (`X-Robots-Tag: noindex`).
 */
export const nextEditionLaunched = true;

/**
 * The short edition name the site shows beside "cmux": "NEXT" before launch,
 * "2.0" after it (the header's section label, the landing page heading).
 */
export function nextEditionShortName(launched: boolean = nextEditionLaunched): string {
  return launched ? "2.0" : "NEXT";
}

/**
 * `text` with the product name for the launch state: every "cmux NEXT"
 * becomes "cmux 2.0" once launched. "cmux NEXT NIGHTLY" stays, since it names
 * the nightly build, not the release. Every locale keeps "cmux NEXT" as is in
 * its messages, so this works on translated text too.
 */
export function withNextEditionName(text: string, launched: boolean = nextEditionLaunched): string {
  return launched ? text.replace(/cmux NEXT(?! NIGHTLY)/gu, `cmux ${nextEditionShortName(true)}`) : text;
}

/** The URL prefix of the cmux NEXT copy of the site. */
export const nextEditionPrefix = "/next";

/**
 * Paths (without a locale or /next) that have a cmux NEXT page of their own under
 * app/[locale]/(landing)/next: the home page, the docs, and pricing ("coming soon", so the NEXT
 * site never sells classic cmux's plans). Every other path is shared by both.
 */
const ownPathPattern = /^\/(?:docs(?:\/.*)?|pricing)?$/u;

/**
 * Paths (without a locale or /next) of pages both editions share that also answer under /next
 * after launch: /next/blog serves /blog with cmux NEXT's links. Classic-only pages (the dashboard,
 * billing, downloads, sign-in) are not here, so /next/<them> redirects to the root page.
 */
const sharedPathPattern =
  /^\/(?:blog|community|download\/confirmation|assets|art|jobs|guides|compare|support|enterprise|wall-of-love|privacy-policy|terms-of-service|eula)(?:\/.*)?$/u;

/** The URL prefix of classic cmux's home page after launch (cmux.com/classic). */
export const classicEditionPrefix = "/classic";

const localePrefixPattern = /^\/([a-z]{2}(?:-[A-Z]{2})?)(?=\/|$)/u;

/** What the proxy does with a request path for the cmux NEXT copy of the site. */
export type NextEditionRoute =
  /** Serve the cmux NEXT page at `pathname` (an internal rewrite). */
  | { kind: "rewrite"; pathname: string; locale: string | null; noindex: boolean }
  /** Send the browser to `pathname` (permanently, unless it is a 307 fallback). */
  | { kind: "redirect"; pathname: string; status?: 307 }
  /** Let the normal routes serve the path; `noindex` marks a /next page before launch. */
  | { kind: "pass"; noindex: boolean };

/**
 * Splits a request path into its locale prefix (when it names one of
 * `locales`) and the rest, which always starts with a slash.
 */
function splitLocale(pathname: string, locales: readonly string[]) {
  const match = pathname.match(localePrefixPattern);
  if (match && locales.includes(match[1])) {
    const rest = pathname.slice(match[0].length);
    return { locale: match[1], rest: rest === "" ? "/" : rest };
  }
  return { locale: null, rest: pathname };
}

/** The path under `prefix`, or null when `rest` is not under it. */
function stripPrefix(rest: string, prefix: string): string | null {
  if (rest === prefix || rest === `${prefix}/`) return "/";
  if (rest.startsWith(`${prefix}/`)) return rest.slice(prefix.length);
  return null;
}

function trimTrailingSlash(path: string): string {
  return path.length > 1 ? path.replace(/\/+$/u, "") : path;
}

/** `path` (starting with a slash) under the locale prefix, "/" for the bare root. */
function localized(locale: string | null, path: string): string {
  const target = trimTrailingSlash(`${locale ? `/${locale}` : ""}${path}`);
  return target === "" ? "/" : target;
}

/**
 * nextEditionRoute after launch: only the home page changes hands. cmux.com serves cmux NEXT's home,
 * /classic serves classic cmux's, and every other root URL stays classic cmux's.
 */
function launchedRoute(
  rest: string,
  underNext: string | null,
  locale: string | null,
  defaultLocale: string,
  nextOnlyDocSlugs: ReadonlySet<string>,
): NextEditionRoute {
  if (underNext !== null) {
    const path = trimTrailingSlash(underNext);
    // cmux NEXT's docs and pricing keep their /next URLs; the root ones stay classic cmux's.
    if (path !== "/" && ownPathPattern.test(path)) return { kind: "pass", noindex: false };
    // Pages both editions share (blog, community, ...) also answer under /next, so cmux NEXT's
    // header and footer stay on cmux NEXT. The root URL is the one search engines index.
    if (sharedPathPattern.test(path)) {
      return { kind: "rewrite", pathname: `/${locale ?? defaultLocale}${path}`, locale, noindex: true };
    }
    return { kind: "redirect", pathname: localized(locale, path) };
  }
  const underClassic = stripPrefix(rest, classicEditionPrefix);
  if (underClassic !== null) {
    const path = trimTrailingSlash(underClassic);
    // Classic cmux's other pages never moved: /classic/<page> is <page>.
    if (path !== "/") return { kind: "redirect", pathname: localized(locale, path) };
    return { kind: "rewrite", pathname: `/${locale ?? defaultLocale}`, locale, noindex: false };
  }
  // A docs link only cmux NEXT has a page for (shipped NEXT builds link cmux.com/docs/server)
  // goes to its /next/docs page; classic docs keep every slug they have. Temporary, so a classic
  // page added at that slug later takes it back.
  const docSlug = rest.match(/^\/docs\/([^/]+)/u)?.[1];
  if (docSlug && nextOnlyDocSlugs.has(docSlug)) {
    return { kind: "redirect", pathname: localized(locale, `${nextEditionPrefix}${rest}`), status: 307 };
  }
  if (trimTrailingSlash(rest) === "/") {
    return { kind: "rewrite", pathname: `/${locale ?? defaultLocale}${nextEditionPrefix}`, locale, noindex: false };
  }
  return { kind: "pass", noindex: false };
}

/** The path under /next, or null when `rest` is not a /next path. */
function stripNextPrefix(rest: string): string | null {
  return stripPrefix(rest, nextEditionPrefix);
}

/**
 * Where a request path goes. `defaultLocale` is the locale the site serves
 * without a prefix; an internal rewrite always names a locale, because every
 * page lives under app/[locale].
 *
 * @param pathname the request path, with or without a locale prefix.
 * @param locales every locale the site serves.
 * @param defaultLocale the unprefixed locale.
 * @param launched whether cmux NEXT is the main site (`nextEditionLaunched`).
 * @param nextOnlyDocSlugs docs slugs only cmux NEXT has a page for; after launch /docs/<slug>
 *   goes to /next/docs/<slug>.
 */
export function nextEditionRoute(
  pathname: string,
  locales: readonly string[],
  defaultLocale: string,
  launched: boolean = nextEditionLaunched,
  nextOnlyDocSlugs: ReadonlySet<string> = new Set(),
): NextEditionRoute {
  // Files (public/next/*.webp and the like) are served as they are.
  if (/\.[^/]*$/u.test(pathname)) return { kind: "pass", noindex: false };
  const { locale, rest } = splitLocale(pathname, locales);
  const underNext = stripNextPrefix(rest);

  if (launched) return launchedRoute(rest, underNext, locale, defaultLocale, nextOnlyDocSlugs);

  if (underNext === null) return { kind: "pass", noindex: false };
  if (ownPathPattern.test(trimTrailingSlash(underNext))) {
    return { kind: "pass", noindex: true };
  }
  return {
    kind: "rewrite",
    pathname: trimTrailingSlash(`/${locale ?? defaultLocale}${underNext}`),
    locale,
    noindex: true,
  };
}

/**
 * The href of a page in the cmux NEXT copy of the site: under /next (`/next/docs`, `/next/blog`),
 * except the home page, which is `/` after launch.
 */
export function nextEditionHref(path: string, launched: boolean = nextEditionLaunched): string {
  if (path === "/") return launched ? "/" : nextEditionPrefix;
  return `${nextEditionPrefix}${path}`;
}

/**
 * The href of a page on classic cmux's site: its root path, except the home page, which is
 * /classic after launch. /docs, /pricing, /dashboard and the rest never move, so shipped classic
 * apps need no update.
 */
export function classicEditionHref(path: string, launched: boolean = nextEditionLaunched): string {
  return launched && path === "/" ? classicEditionPrefix : path;
}

/**
 * Whether a page path (without its locale) is on cmux NEXT's copy of the site after launch: the
 * home page, the iOS companion page at /ios, and /next/...
 */
export function isNextEditionPath(path: string, launched: boolean = nextEditionLaunched): boolean {
  return launched && (
    path === "/" || trimTrailingSlash(path) === "/ios" || stripPrefix(path, nextEditionPrefix) !== null
  );
}

/**
 * Where an internal link on a page goes, so a cmux NEXT page under /next keeps its links on
 * cmux NEXT: from /next/blog, a link to /blog/zen-of-cmux becomes /next/blog/zen-of-cmux.
 * Classic pages, links to pages without a /next copy, and anything before launch are unchanged.
 *
 * @param currentPath the current page's path without its locale.
 * @param href the link's target path.
 */
export function editionLinkHref(
  currentPath: string,
  href: string,
  launched: boolean = nextEditionLaunched,
): string {
  if (!launched || stripPrefix(currentPath, nextEditionPrefix) === null) return href;
  if (!href.startsWith("/") || stripPrefix(href, nextEditionPrefix) !== null) return href;
  const path = href.split(/[?#]/u)[0];
  return sharedPathPattern.test(trimTrailingSlash(path)) ? `${nextEditionPrefix}${href}` : href;
}
