import { useLocale, useTranslations } from "next-intl";
import { Link } from "../../../i18n/navigation";
import { nextEditionLaunched } from "@/app/lib/next-edition";
import { crossEditionHref } from "./site-hrefs";

const linkClass =
  "text-foreground underline underline-offset-2 decoration-link-underline transition-colors hover:decoration-foreground";

/**
 * One quiet line under the home page's Download button that leads to cmux v2: the /next preview
 * before launch, and the site root (a full page load out of classic cmux) after it.
 */
export function NextCallout({ className }: { className?: string }) {
  const t = useTranslations("home");
  const locale = useLocale();
  return (
    <p className={`text-[13px] text-muted ${className ?? ""}`}>
      {t.rich("nextCallout", {
        link: (chunks) =>
          nextEditionLaunched ? (
            <a href={crossEditionHref(locale, "/")} className={linkClass}>
              {chunks}
            </a>
          ) : (
            <Link href="/next" className={linkClass}>
              {chunks}
            </Link>
          ),
      })}
    </p>
  );
}
