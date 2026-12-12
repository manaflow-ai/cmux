import { getTranslations } from "next-intl/server";
import { getLocale } from "next-intl/server";
import { crossEditionHref } from "@/app/[locale]/components/site-hrefs";
import { SiteHeader } from "@/app/[locale]/components/site-header";
import { SiteFooter } from "@/app/[locale]/components/site-footer";
import { classicEditionHref, nextEditionLaunched } from "@/app/lib/next-edition";

// The cmux NEXT copy of the site stays out of search until it ships (app/lib/next-edition.ts).
export const metadata = nextEditionLaunched ? {} : { robots: { index: false, follow: true } };

const linkClass =
  "text-foreground underline underline-offset-2 decoration-link-underline transition-colors hover:decoration-foreground";

/**
 * /next/pricing: cmux NEXT pricing is not out yet, so the NEXT copy of the site says "Coming
 * soon" and links to classic cmux's plans instead of selling them under the NEXT name.
 */
export default async function NextPricingPage() {
  const t = await getTranslations("next.pricing");
  const nav = await getTranslations("nav");
  const locale = await getLocale();
  return (
    <div className="min-h-screen">
      <SiteHeader section={nav("pricing")} edition="next" />
      <main className="mx-auto w-full max-w-2xl px-6 pb-24 pt-16">
        <h1 className="mb-3 text-2xl font-semibold tracking-tight">{nav("pricing")}</h1>
        <p className="mb-2 text-[15px]">{t("comingSoon")}</p>
        <p className="text-[15px] text-muted">
          {t.rich("classicLink", {
            link: (chunks) => (
              // A full page load onto the classic site (site-hrefs.ts says why).
              <a href={crossEditionHref(locale, classicEditionHref("/pricing"))} className={linkClass}>
                {chunks}
              </a>
            ),
          })}
        </p>
      </main>
      <SiteFooter edition="next" />
    </div>
  );
}
