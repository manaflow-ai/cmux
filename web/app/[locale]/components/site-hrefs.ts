import { routing } from "@/i18n/routing";
import {
  classicEditionHref,
  isClassicEditionPath,
  nextEditionHref,
  nextEditionLaunched,
} from "@/app/lib/next-edition";

/** The copy of the site a page is on: cmux NEXT's or classic cmux's. */
export type SiteEdition = "next" | "classic";

/** Where the header's logo and links go on one copy of the site. */
export interface SiteHrefs {
  edition: SiteEdition;
  home: string;
  docs: string;
  blog: string;
  changelog: string;
  community: string;
  pricing: string;
}

/**
 * The header links for a page. Before launch, cmux NEXT's own pages (edition "next") link to
 * /next/..., and every other page is classic cmux at the root. After launch cmux NEXT is the root
 * and classic cmux lives under /classic: a page is classic when it says so or its path is under
 * /classic, and its home and docs links stay there; pricing, blog, community and the changelog
 * keep their root URLs (classicEditionHref). cmux NEXT's pricing is /next/pricing.
 *
 * @param edition the page's own copy, when it has one.
 * @param pathname the page's path without its locale, for shared pages.
 */
export function siteHrefs(
  edition: SiteEdition | undefined,
  pathname: string,
  launched: boolean = nextEditionLaunched,
): SiteHrefs {
  const resolved: SiteEdition =
    edition ?? (launched && !isClassicEditionPath(pathname, launched) ? "next" : "classic");
  if (resolved === "next") {
    return {
      edition: "next",
      home: nextEditionHref("/", launched),
      docs: nextEditionHref("/docs", launched),
      blog: "/blog",
      changelog: "/docs/changelog",
      community: "/community",
      pricing: nextEditionHref("/pricing", launched),
    };
  }
  const classic = (path: string) => classicEditionHref(path, launched);
  return {
    edition: "classic",
    home: classic("/"),
    docs: classic("/docs/getting-started"),
    blog: classic("/blog"),
    changelog: classic("/docs/changelog"),
    community: classic("/community"),
    pricing: classic("/pricing"),
  };
}

/**
 * The localized URL of a page on the other copy of the site. Links between cmux v2 and classic
 * cmux use it on a plain <a> (a full page load): the two are separate route trees, and a client
 * navigation across them keeps the old page's tree mounted.
 */
export function crossEditionHref(locale: string, path: string): string {
  // localePrefix "as-needed": the default locale has no prefix.
  if (locale === routing.defaultLocale) return path;
  return path === "/" ? `/${locale}` : `/${locale}${path}`;
}
