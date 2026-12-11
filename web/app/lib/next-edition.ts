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
export const nextEditionLaunched = false;

/**
 * The short edition name the site shows beside "cmux": "NEXT" before launch,
 * "1.0" after it (the header's section label, the landing page heading).
 */
export function nextEditionShortName(launched: boolean = nextEditionLaunched): string {
  return launched ? "1.0" : "NEXT";
}

/**
 * `text` with the product name for the launch state: every "cmux NEXT"
 * becomes "cmux 1.0" once launched. "cmux NEXT NIGHTLY" stays, since it names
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
 * Before launch, cmux NEXT also has its own /next/pricing ("coming soon"), so the NEXT copy of the
 * site never sells classic cmux's plans. After launch /pricing stays the shared pricing page until
 * cmux NEXT pricing ships.
 */
const prelaunchOwnPathPattern = /^\/(?:docs(?:\/.*)?|pricing)?$/u;

const localePrefixPattern = /^\/([a-z]{2}(?:-[A-Z]{2})?)(?=\/|$)/u;

/** What the proxy does with a request path for the cmux NEXT copy of the site. */
export type NextEditionRoute =
  /** Serve the cmux NEXT page at `pathname` (an internal rewrite). */
  | { kind: "rewrite"; pathname: string; locale: string | null; noindex: boolean }
  /** Send the browser to `pathname` (a permanent redirect). */
  | { kind: "redirect"; pathname: string }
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

/** The path under /next, or null when `rest` is not a /next path. */
function stripNextPrefix(rest: string): string | null {
  if (rest === nextEditionPrefix || rest === `${nextEditionPrefix}/`) return "/";
  if (rest.startsWith(`${nextEditionPrefix}/`)) return rest.slice(nextEditionPrefix.length);
  return null;
}

function trimTrailingSlash(path: string): string {
  return path.length > 1 ? path.replace(/\/+$/u, "") : path;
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
 */
export function nextEditionRoute(
  pathname: string,
  locales: readonly string[],
  defaultLocale: string,
  launched: boolean = nextEditionLaunched,
): NextEditionRoute {
  // Files (public/next/*.webp and the like) are served as they are.
  if (/\.[^/]*$/u.test(pathname)) return { kind: "pass", noindex: false };
  const { locale, rest } = splitLocale(pathname, locales);
  const underNext = stripNextPrefix(rest);
  const prefix = locale ? `/${locale}` : "";

  if (launched) {
    if (underNext !== null) {
      const target = trimTrailingSlash(`${prefix}${underNext}`);
      return { kind: "redirect", pathname: target === "" ? "/" : target };
    }
    if (ownPathPattern.test(trimTrailingSlash(rest))) {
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

  if (underNext === null) return { kind: "pass", noindex: false };
  if (prelaunchOwnPathPattern.test(trimTrailingSlash(underNext))) {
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
 * launch, `/docs` after it.
 */
export function nextEditionHref(path: string, launched: boolean = nextEditionLaunched): string {
  if (launched) return path;
  return path === "/" ? nextEditionPrefix : `${nextEditionPrefix}${path}`;
}

/**
 * The href of a page on classic cmux's site: the root paths before launch. At launch, classic
 * cmux moves under /classic (cmux.com/classic, cmux.com/classic/pricing) and this is the one place
 * to point there.
 */
export function classicEditionHref(path: string): string {
  return path;
}
