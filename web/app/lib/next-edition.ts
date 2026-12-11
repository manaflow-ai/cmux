import { fixedDocsLinkFallback } from "./docs-link-fallbacks";

/**
 * cmux NEXT's copy of the site lives under /next until cmux NEXT ships.
 *
 * Launch is one line: set `nextEditionLaunched` to true. Then the pages cmux
 * NEXT has its own copy of (the home page and the docs) serve at their root
 * paths, every /next URL redirects to the same path without /next, and every
 * other page serves as it does today. Nothing is copied by hand.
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
 * Paths (without a locale or /next) that have a cmux NEXT page of their own
 * under app/[locale]/(landing)/next. Every other path is shared by both.
 */
const ownPathPattern = /^\/(?:docs(?:\/.*)?)?$/u;

/**
 * cmux NEXT also has its own pricing page ("coming soon"), so the NEXT site never sells classic
 * cmux's plans. It stays at /next/pricing after launch: /pricing (with /dashboard, the Stripe
 * returns and every other URL shipped classic apps open) keeps serving classic cmux.
 */
const ownOrPricingPattern = /^\/(?:docs(?:\/.*)?|pricing)?$/u;

/** cmux NEXT's pages that keep their /next URL after launch, because classic owns the root one. */
const nextOnlyPathPattern = /^\/pricing$/u;

/** The URL prefix of classic cmux's copy of the site after launch (cmux.com/classic). */
export const classicEditionPrefix = "/classic";

/** The docs changelog: shared by both sites, served by the classic docs zone. */
const sharedDocsPattern = /^\/docs\/(?:changelog|nightly)(?:\/.*)?$/u;

const localePrefixPattern = /^\/([a-z]{2}(?:-[A-Z]{2})?)(?=\/|$)/u;

/** What the proxy does with a request path for the cmux NEXT copy of the site. */
export type NextEditionRoute =
  /** Serve the cmux NEXT page at `pathname` (an internal rewrite). */
  | { kind: "rewrite"; pathname: string; locale: string | null; noindex: boolean }
  /** Send the browser to `pathname` (permanently unless it is a fallback). */
  | { kind: "redirect"; pathname: string; status?: 307 }
  /** Let the normal routes serve the path; `noindex` marks a /next page before launch. */
  | { kind: "pass"; noindex: boolean }
  /**
   * A classic docs page at /classic/docs/...: the classic docs zone serves it (next.config.ts
   * rewrites it there), so the proxy must hand it on untouched.
   */
  | { kind: "classic-docs" };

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

/**
 * Where a /classic path goes after launch: the classic home serves under the /classic URL (an
 * internal rewrite), and classic docs go to the classic docs zone. Every other classic page
 * (pricing, blog, community, ...) still lives at its root URL, so /classic/<page> redirects there.
 */
function classicRoute(under: string, locale: string | null, defaultLocale: string): NextEditionRoute {
  const path = trimTrailingSlash(under);
  if (path === "/docs" || path.startsWith("/docs/")) return { kind: "classic-docs" };
  if (path !== "/") return { kind: "redirect", pathname: `${locale ? `/${locale}` : ""}${path}` };
  return {
    kind: "rewrite",
    pathname: `/${locale ?? defaultLocale}`,
    locale,
    noindex: false,
  };
}

/** The path under /next, or null when `rest` is not a /next path. */
function stripNextPrefix(rest: string): string | null {
  if (rest === nextEditionPrefix || rest === `${nextEditionPrefix}/`) return "/";
  if (rest.startsWith(`${nextEditionPrefix}/`)) return rest.slice(nextEditionPrefix.length);
  return null;
}

function trimTrailingSlash(path: string): string {
  return path.length > 1 ? path.replace(/\/+$/u, "") : path;
}

/** nextEditionRoute after launch: cmux NEXT at the root, classic home and docs under /classic. */
function launchedRoute(
  rest: string,
  underNext: string | null,
  locale: string | null,
  defaultLocale: string,
  ownDocSlugs: ReadonlySet<string> | undefined,
): NextEditionRoute {
  const prefix = locale ? `/${locale}` : "";
  if (underNext !== null && nextOnlyPathPattern.test(trimTrailingSlash(underNext))) {
    return { kind: "pass", noindex: false };
  }
  if (underNext !== null) {
    const target = trimTrailingSlash(`${prefix}${underNext}`);
    return { kind: "redirect", pathname: target === "" ? "/" : target };
  }
  const underClassic = stripPrefix(rest, classicEditionPrefix);
  if (underClassic !== null) return classicRoute(underClassic, locale, defaultLocale);
  const path = trimTrailingSlash(rest);
  // A classic docs page NEXT has no page for (old links, shipped classic apps) moves to its
  // classic copy instead of a 404. The changelog stays shared.
  const docSlug = path.match(/^\/docs\/([^/]+)/u)?.[1];
  if (sharedDocsPattern.test(path)) return { kind: "pass", noindex: false };
  // NEXT's Getting started is its docs index.
  if (docSlug === "getting-started") return { kind: "redirect", pathname: `${prefix}/docs` };
  if (docSlug && ownDocSlugs && !ownDocSlugs.has(docSlug)) {
    const fallback = fixedDocsLinkFallback(path);
    return fallback
      ? { kind: "redirect", pathname: `${prefix}${classicEditionPrefix}${fallback}`, status: 307 }
      : { kind: "redirect", pathname: `${prefix}${classicEditionPrefix}${path}` };
  }
  if (ownPathPattern.test(path)) {
    const own = trimTrailingSlash(`${nextEditionPrefix}${rest}`);
    return {
      kind: "rewrite",
      pathname: `/${locale ?? defaultLocale}${own}`,
      locale,
      noindex: false,
    };
  }
  return { kind: "pass", noindex: false };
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
 * @param ownDocSlugs the slugs cmux NEXT has docs pages for; after launch another /docs/<slug>
 *   redirects to /classic/docs/<slug>.
 */
export function nextEditionRoute(
  pathname: string,
  locales: readonly string[],
  defaultLocale: string,
  launched: boolean = nextEditionLaunched,
  ownDocSlugs?: ReadonlySet<string>,
): NextEditionRoute {
  // Files (public/next/*.webp and the like) are served as they are.
  if (/\.[^/]*$/u.test(pathname)) return { kind: "pass", noindex: false };
  const { locale, rest } = splitLocale(pathname, locales);
  const underNext = stripNextPrefix(rest);

  if (launched) return launchedRoute(rest, underNext, locale, defaultLocale, ownDocSlugs);

  if (underNext === null) return { kind: "pass", noindex: false };
  if (ownOrPricingPattern.test(trimTrailingSlash(underNext))) {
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
 * The href of a page in the cmux NEXT copy of the site: `/next/docs` before
 * launch, `/docs` after it. Pricing keeps `/next/pricing`, since /pricing stays classic's.
 */
export function nextEditionHref(path: string, launched: boolean = nextEditionLaunched): string {
  if (launched && !nextOnlyPathPattern.test(path)) return path;
  return path === "/" ? nextEditionPrefix : `${nextEditionPrefix}${path}`;
}

/**
 * The href of a page on classic cmux's site: the root paths before launch. After it only the home
 * page and docs move (cmux.com/classic, cmux.com/classic/docs/...); /pricing, /dashboard and the
 * rest keep their root URLs, so shipped classic apps need no update.
 */
export function classicEditionHref(path: string, launched: boolean = nextEditionLaunched): string {
  if (!launched || path.startsWith(`${classicEditionPrefix}/`) || path === classicEditionPrefix) return path;
  if (path === "/") return classicEditionPrefix;
  // Only the home page and the docs moved; pricing, blog, the changelog and the rest stay at the root.
  const isClassicDocs = (path === "/docs" || path.startsWith("/docs/")) && !sharedDocsPattern.test(path);
  return isClassicDocs ? `${classicEditionPrefix}${path}` : path;
}

/** Whether a path (without its locale) is on classic cmux's copy of the site. */
export function isClassicEditionPath(path: string, launched: boolean = nextEditionLaunched): boolean {
  return launched && (path === classicEditionPrefix || path.startsWith(`${classicEditionPrefix}/`));
}
