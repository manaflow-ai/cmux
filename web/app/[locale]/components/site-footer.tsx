import { getLocale, getTranslations } from "next-intl/server";
import { Link } from "../../../i18n/navigation";
import {
  fallbackContentLocales,
  jobsContentLocales,
} from "../../../i18n/locale-availability";
import type { Locale } from "../../../i18n/routing";
import { LanguageSwitcher } from "./language-switcher";
import { ContentLocaleLink } from "./content-locale-link";
import { getCurrentYear } from "@/app/lib/current-year";
import { officialProfiles } from "@/app/lib/site-identity";
import { FooterEditionSwitch } from "./footer-edition-switch";
import { siteHrefs, type SiteEdition } from "./site-hrefs";
import { nextEditionHref } from "@/app/lib/next-edition";

function isExternal(href: string) {
  return href.startsWith("http") || href.startsWith("mailto:");
}

type FooterLink = {
  label: string;
  href: string;
  unlocalized?: boolean;
  contentLocales?: readonly Locale[];
};

type FooterColumn = {
  heading: string;
  links: FooterLink[];
};

/**
 * The site footer. Its links follow the page's copy of the site: cmux NEXT's pages link
 * /next/pricing, /next/docs, /next/blog and the other /next pages; classic cmux's link the root
 * pages and /nightly.
 *
 * @param edition the page's copy, when the caller knows it; otherwise it comes from the path.
 */
export async function SiteFooter({ edition }: { edition?: SiteEdition } = {}) {
  const t = await getTranslations("footer");
  const locale = await getLocale();
  const year = await getCurrentYear();

  const columnsFor = (siteEdition: SiteEdition): FooterColumn[] => {
  const hrefs = siteHrefs(siteEdition, "/");
  const isNext = siteEdition === "next";
  // A shared page (blog, community, ...): cmux NEXT's copy answers under /next.
  const shared = (path: string) => (isNext ? nextEditionHref(path) : path);
  return [
    {
      heading: t("product"),
      links: [
        {
          label: t("pricing"),
          href: hrefs.pricing,
          // cmux NEXT's pricing page is English only.
          contentLocales: isNext ? undefined : fallbackContentLocales,
        },
        { label: t("blog"), href: hrefs.blog },
        { label: t("community"), href: hrefs.community },
        // /nightly serves classic cmux's nightly builds.
        ...(isNext ? [] : [{ label: t("nightly"), href: "/nightly" }]),
        { label: t("assets"), href: shared("/assets") },
        { label: t("art"), href: shared("/art") },
        {
          label: t("jobs"),
          href: shared("/jobs"),
          contentLocales: jobsContentLocales,
        },
      ] satisfies FooterLink[],
    },
    {
      heading: t("resources"),
      links: [
        { label: t("docs"), href: hrefs.docs },
        { label: t("guides"), href: shared("/guides") },
        { label: t("compare"), href: shared("/compare") },
        { label: t("changelog"), href: "/docs/changelog" },
        { label: t("support"), href: shared("/support") },
      ] satisfies FooterLink[],
    },
    {
      heading: t("legal"),
      links: [
        { label: t("privacy"), href: shared("/privacy-policy") },
        { label: t("terms"), href: shared("/terms-of-service"), unlocalized: true },
        { label: t("eula"), href: shared("/eula"), unlocalized: true },
      ] satisfies FooterLink[],
    },
    {
      heading: t("social"),
      links: [
        { label: t("github"), href: officialProfiles.github },
        { label: t("twitter"), href: officialProfiles.x },
        { label: t("discord"), href: officialProfiles.discord },
        { label: t("contact"), href: "mailto:founders@cmux.com" },
      ] satisfies FooterLink[],
    },
  ];
  };

  const grid = (siteEdition: SiteEdition) => (
        <div className="grid grid-cols-2 sm:grid-cols-4 gap-8">
          {columnsFor(siteEdition).map((col) => (
            <div key={col.heading}>
              <h3 className="text-xs font-medium text-muted tracking-tight mb-3">
                {col.heading}
              </h3>
              <ul className="space-y-2">
                {col.links.map((link) => {
                  const item = (
                    <li key={link.href}>
                      {isExternal(link.href) || link.unlocalized ? (
                        <a
                          href={link.href}
                          target={isExternal(link.href) ? "_blank" : undefined}
                          rel={
                            isExternal(link.href)
                              ? "noopener noreferrer"
                              : undefined
                          }
                          className="text-sm text-muted hover:text-foreground transition-colors"
                        >
                          {link.label}
                        </a>
                      ) : link.contentLocales ? (
                        <ContentLocaleLink
                          href={link.href}
                          currentLocale={locale}
                          contentLocales={link.contentLocales}
                          className="text-sm text-muted hover:text-foreground transition-colors"
                        >
                          {link.label}
                        </ContentLocaleLink>
                      ) : (
                        <Link
                          href={link.href}
                          className="text-sm text-muted hover:text-foreground transition-colors"
                        >
                          {link.label}
                        </Link>
                      )}
                    </li>
                  );
                  return item;
                })}
              </ul>
            </div>
          ))}
        </div>
  );

  return (
    <footer className="mt-16">
      <div className="max-w-2xl mx-auto px-6 py-12">
        <FooterEditionSwitch edition={edition} next={grid("next")} classic={grid("classic")} />
        <div className="flex items-center justify-between mt-10">
          <p className="text-xs text-muted">
            {t("copyright", { year })}
            <span aria-hidden className="mx-2">
              ·
            </span>
            <a
              href={officialProfiles.github}
              target="_blank"
              rel="noopener noreferrer"
              className="hover:text-foreground transition-colors"
            >
              {t("openSource")}
            </a>
          </p>
          <LanguageSwitcher />
        </div>
      </div>
    </footer>
  );
}
