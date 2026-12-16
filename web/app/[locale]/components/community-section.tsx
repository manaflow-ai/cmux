import { useLocale, useTranslations } from "next-intl";
import {
  testimonials,
  getTestimonialSubtitle,
  getTestimonialTranslation,
} from "@/app/[locale]/testimonials";

/**
 * The home page's Community list: what people say about cmux, linked to where
 * they said it. With `fold`, only the first `fold.shown` quotes show and the
 * rest open under a "more" summary, like the /next FAQ.
 */
export function CommunitySection({
  className = "mb-10",
  fold,
}: {
  className?: string;
  fold?: { shown: number; label: string };
}) {
  const t = useTranslations("home");
  const tt = useTranslations("testimonials");
  const tst = useTranslations("testimonialSubtitles");
  const locale = useLocale();
  const list = (items: typeof testimonials) => (
      <ul
        data-dev="community-ul"
        className="text-[15px]"
        style={{
          lineHeight: 1.5,
          display: "flex",
          flexDirection: "column",
          gap: 16,
        }}
      >
        {items.map((item) => {
          const translation = getTestimonialTranslation(item, locale, tt);
          const subtitle = getTestimonialSubtitle(item, tst);
          return (
          <li key={item.url}>
            <span>
              <a
                href={item.url}
                target="_blank"
                rel="noopener noreferrer"
                className="group"
              >
                <span className="text-muted group-hover:text-foreground transition-colors">
                  &quot;{item.text}&quot;
                </span>
                {translation && (
                  <span className="text-muted/60 text-xs italic">
                    {" "}
                    — {translation}
                  </span>
                )}
              </a>{" "}
              <a
                href={item.url}
                target="_blank"
                rel="noopener noreferrer"
                className="inline-flex items-center gap-1 text-muted hover:text-foreground transition-colors"
              >
                —
                {item.avatar && (
                  <img
                    src={item.avatar}
                    alt={item.name}
                    width={16}
                    height={16}
                    loading="lazy"
                    decoding="async"
                    className="rounded-full inline-block object-cover"
                  />
                )}
                {item.name}
                {subtitle ? `, ${subtitle}` : ""}
              </a>
            </span>
          </li>
          );
        })}
      </ul>
  );
  return (
    <section data-dev="community" className={className}>
      <h2 className="text-xs font-medium text-muted tracking-tight mb-3">
        {t("communitySection")}
      </h2>
      {list(fold ? testimonials.slice(0, fold.shown) : testimonials)}
      {fold && testimonials.length > fold.shown && (
        <details className="next-faq-more mt-5">
          <summary className="cursor-pointer text-[15px] font-medium text-muted hover:text-foreground">
            {fold.label}
          </summary>
          <div className="mt-4">{list(testimonials.slice(fold.shown))}</div>
        </details>
      )}
    </section>
  );
}
