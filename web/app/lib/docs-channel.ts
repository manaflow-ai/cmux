import { nextEditionLaunched } from "./next-edition";

export type DocsChannel = "release" | "nightly";

const productionOrigin = "https://cmux.com";
const defaultReleaseDocsOrigin = "https://cmux-docs-release.vercel.app";
const defaultNightlyDocsOrigin = "https://cmux-docs-nightly.vercel.app";
const docsPathnamePattern = /^\/(?:[a-z]{2}(?:-[A-Z]{2})?\/)?docs(?:\/|$)/u;

/**
 * The deployment that serves cmux.com/docs. The main site rewrites every docs
 * path there, and it is built from the latest release tag, not from main.
 */
export function releaseDocsOrigin(
  env: Readonly<Record<string, string | undefined>> = process.env,
): string {
  return env.CMUX_RELEASE_DOCS_ORIGIN ?? defaultReleaseDocsOrigin;
}

/** The deployment that serves cmux.com/docs/nightly, built from main. */
export function nightlyDocsOrigin(
  env: Readonly<Record<string, string | undefined>> = process.env,
): string {
  return env.CMUX_NIGHTLY_DOCS_ORIGIN ?? defaultNightlyDocsOrigin;
}

/** Whether a deployment is a docs zone rather than the main site. */
export function isDocsZoneDeployment(
  env: Readonly<Record<string, string | undefined>> = process.env,
): boolean {
  return env.CMUX_DOCS_CHANNEL === "release" || env.CMUX_DOCS_CHANNEL === "nightly";
}

/** Whether a pathname, with or without a locale prefix, is a docs path. */
export function isDocsPathname(pathname: string): boolean {
  return docsPathnamePattern.test(pathname);
}

export function docsChannel(): DocsChannel {
  return process.env.CMUX_DOCS_CHANNEL === "nightly" ? "nightly" : "release";
}

export function docsCanonicalOrigin(): string {
  return productionOrigin;
}

export function docsPathAvailableInChannel(
  channel: DocsChannel,
  pathname: string,
): boolean {
  const releasePath = pathname.replace(/\/docs\/nightly(?=\/|$)/, "/docs");
  return channel === "nightly" || !/\/docs\/(?:base|next)(?=\/|$)/.test(releasePath);
}

export function docsChannelUrl(
  channel: DocsChannel,
  pathname: string,
  search = "",
  hash = "",
): string {
  const releasePath = pathname.replace(/\/docs\/nightly(?=\/|$)/, "/docs");
  const releaseFallback = docsPathAvailableInChannel("release", releasePath)
    ? releasePath
    : releasePath.replace(/\/docs\/(?:base|next)(?:\/.*)?$/, "/docs/getting-started");
  const targetPath = channel === "nightly"
    ? releasePath.replace(/\/docs(?=\/|$)/, "/docs/nightly")
    : releaseFallback;
  return `${classicDocsPath(targetPath)}${search}${hash}`;
}

/**
 * After cmux NEXT launches, these docs are classic cmux's and cmux.com serves them under
 * /classic/docs (after any locale), so their links carry that prefix.
 */
function classicDocsPath(path: string, launched: boolean = nextEditionLaunched): string {
  if (!launched || /\/classic\/docs(?=\/|$)/u.test(path)) return path;
  return path.replace(/^((?:\/[a-z]{2}(?:-[A-Z]{2})?)?)\/docs(?=\/|$)/u, "$1/classic/docs");
}

/**
 * A docs path without its locale and nightly prefixes, to match a nav entry.
 * Unlike `docsChannelUrl("release", ...)` it keeps nightly-only pages
 * (Base, cmux-next) instead of falling back to Getting Started.
 */
export function docsNavPath(pathname: string, locale: string): string {
  const releasePath = pathname.replace(/\/docs\/nightly(?=\/|$)/, "/docs");
  const localePrefix = `/${locale}`;
  return releasePath.startsWith(`${localePrefix}/`)
    ? releasePath.slice(localePrefix.length)
    : releasePath;
}

/**
 * Rewrites a docs zone applies to itself. The nightly zone renders every docs
 * link through `docsChannelUrl("nightly", ...)` as /docs/nightly/..., the
 * public path cmux.com rewrites to this zone's /docs/.... Opened on the
 * zone's own host (a preview, the vercel.app address), those links had no
 * route and 404'd, so the zone maps them to its own pages the same way
 * cmux.com does (next.config.ts, the main site's /docs/nightly rewrites).
 */
export function docsZoneSelfRewrites(
  channel: DocsChannel,
): { source: string; destination: string }[] {
  // After cmux NEXT launches, the zone's links carry the /classic prefix cmux.com serves it under.
  const classic = [
    { source: "/classic/docs/nightly", destination: "/docs/getting-started" },
    { source: "/classic/docs/nightly/:path*", destination: "/docs/:path*" },
    { source: "/:locale/classic/docs/nightly", destination: "/:locale/docs/getting-started" },
    { source: "/:locale/classic/docs/nightly/:path*", destination: "/:locale/docs/:path*" },
    { source: "/classic/docs", destination: "/docs" },
    { source: "/classic/docs/:path*", destination: "/docs/:path*" },
    { source: "/:locale/classic/docs", destination: "/:locale/docs" },
    { source: "/:locale/classic/docs/:path*", destination: "/:locale/docs/:path*" },
  ];
  if (channel !== "nightly") return classic;
  return [
    ...classic,
    { source: "/docs/nightly", destination: "/docs/getting-started" },
    { source: "/docs/nightly/:path*", destination: "/docs/:path*" },
    { source: "/:locale/docs/nightly", destination: "/:locale/docs/getting-started" },
    { source: "/:locale/docs/nightly/:path*", destination: "/:locale/docs/:path*" },
  ];
}
