"use client";

import { useLocale, useTranslations } from "next-intl";
import { crossEditionHref } from "./site-hrefs";

/**
 * The strip across the top of every classic cmux page once cmux v2 owns cmux.com: it inverts the
 * page colors (black in light mode, white in dark mode) and leads to cmux v2 at the site root. A
 * plain <a> (a full page load), because the two copies of the site are separate route trees.
 */
export function ClassicBanner() {
  const t = useTranslations("nav");
  const locale = useLocale();
  return (
    <a
      href={crossEditionHref(locale, "/")}
      className="flex h-9 w-full items-center justify-center gap-1.5 bg-foreground px-4 text-[13px] font-medium text-background transition-opacity hover:opacity-90"
    >
      <span>
        {t.rich("tryV2", {
          description: (chunks) => <span className="hidden sm:inline">{chunks}</span>,
        })}
      </span>
      <span aria-hidden="true">→</span>
    </a>
  );
}
