"use client";

import { useLocale, useTranslations } from "next-intl";
import { Link } from "../../../i18n/navigation";
import { fallbackContentLocales } from "../../../i18n/locale-availability";
import posthog from "posthog-js";
import { ContentLocaleLink } from "./content-locale-link";
import { siteHrefs, type SiteHrefs } from "./site-hrefs";

export function NavLinks({
  hrefs = siteHrefs(undefined, "/"),
}: {
  /** Where each link goes, for the copy of the site the page is on (site-hrefs.ts). */
  hrefs?: SiteHrefs;
} = {}) {
  const t = useTranslations("nav");
  const locale = useLocale();
  return (
    <>
      <Link
        href={hrefs.docs}
        className="hover:text-foreground transition-colors"
      >
        {t("docs")}
      </Link>
      <Link
        href={hrefs.blog}
        className="hover:text-foreground transition-colors"
      >
        {t("blog")}
      </Link>
      <Link
        href={hrefs.changelog}
        className="hover:text-foreground transition-colors"
      >
        {t("changelog")}
      </Link>
      <Link
        href={hrefs.community}
        className="hover:text-foreground transition-colors"
      >
        {t("community")}
      </Link>
      <ContentLocaleLink
        href={hrefs.pricing}
        currentLocale={locale}
        contentLocales={fallbackContentLocales}
        onClick={() =>
          posthog.capture("cmuxterm_pricing_nav_clicked", { location: "nav" })
        }
        className="hover:text-foreground transition-colors"
      >
        {t("pricing")}
      </ContentLocaleLink>
      <a
        href="https://github.com/manaflow-ai/cmux"
        target="_blank"
        rel="noopener noreferrer"
        onClick={() => posthog.capture("cmuxterm_github_clicked", { location: "navbar" })}
        className="hover:text-foreground transition-colors"
      >
        {t("github")}
      </a>
    </>
  );
}
