"use client";

import type { ReactNode } from "react";
import { usePathname } from "../../../i18n/navigation";
import { siteHrefs, type SiteEdition } from "./site-hrefs";

/**
 * Shows the footer links of the page's copy of the site: cmux NEXT's (/next/docs, /next/pricing)
 * or classic cmux's (/docs, /pricing). The footer sits in shared layouts that do not know the
 * page, so the edition comes from the path unless a page names it.
 */
export function FooterEditionSwitch({
  edition,
  next,
  classic,
}: {
  edition?: SiteEdition;
  next: ReactNode;
  classic: ReactNode;
}) {
  const pathname = usePathname();
  return siteHrefs(edition, pathname).edition === "next" ? next : classic;
}
