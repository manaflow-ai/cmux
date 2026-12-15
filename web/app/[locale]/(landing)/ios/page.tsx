import { useLocale, useTranslations } from "next-intl";
import { getTranslations } from "next-intl/server";
import { Link } from "@/i18n/navigation";
import { RevealImage } from "@/app/[locale]/components/reveal-image";
import { buildAlternates, openGraphDefaults, seoDescription, twitterSummary } from "@/i18n/seo";
import { SiteHeader } from "@/app/[locale]/components/site-header";
import { BrandLogoLink } from "@/app/[locale]/components/brand-logo-link";
import { GitHubButton } from "@/app/[locale]/components/github-button";
import { AppleMark } from "@/app/[locale]/components/apple-mark";
import {
  ctaButtonBase,
  ctaButtonDefaultSize,
  ctaButtonStyle,
} from "@/app/[locale]/components/cta-styles";
const APP_STORE_URL = "https://apps.apple.com/us/app/cmux/id6783338052";

// The terminal sessions and finished browser capture are identical across languages.
const screenshotLocales = new Set(["en", "de", "es", "fr", "ja", "ko", "ar", "zh-CN", "zh-TW"]);
const assetRoot = "/ios/1.0.1";

function PhoneShot({
  src,
  alt,
  themed = false,
  hero = false,
  delay = 0,
}: {
  src: string;
  alt: string;
  themed?: boolean;
  hero?: boolean;
  delay?: number;
}) {
  // Let the site's theme class select the visible capture. Hidden variants
  // stay lazy so they don't compete with the visible phones for bandwidth.
  const image = (suffix: string, visibility: string) => (
    <RevealImage
      src={`${assetRoot}/${src}${suffix}.webp`}
      width={960}
      height={1979}
      alt={alt}
      delay={delay}
      fetchPriority={hero ? "high" : undefined}
      sizes={hero ? "(max-width: 640px) 42vw, 300px" : "(max-width: 640px) 90vw, 300px"}
      className={`${visibility} w-full h-auto`}
    />
  );

  return (
    <div className={hero ? "drop-shadow-[0_24px_56px_rgba(0,0,0,0.5)]" : "drop-shadow-[0_18px_40px_rgba(0,0,0,0.45)]"}>
      {themed ? (
        <>
          {image("-light", "block dark:hidden")}
          {image("-dark", "hidden dark:block")}
        </>
      ) : image("", "block")}
    </div>
  );
}

export async function generateMetadata({
  params,
}: {
  params: Promise<{ locale: string }>;
}) {
  const { locale } = await params;
  const t = await getTranslations({ locale, namespace: "ios" });
  const alternates = buildAlternates(locale, "/ios");
  const title = t("metaTitle");
  const description = seoDescription(locale, t("metaDescription"));
  return {
    title,
    description,
    alternates,
    openGraph: {
      ...openGraphDefaults(locale, "website"),
      title,
      description,
      url: alternates.canonical,
    },
    twitter: twitterSummary(locale, title, description),
  };
}

export default function IosLanding() {
  const t = useTranslations("ios");
  const common = useTranslations("common");
  const locale = useLocale();
  const language = screenshotLocales.has(locale) ? locale : "en";
  const gallery = [
    { src: "terminal-claude", name: t("terminalLabel", { name: "Claude Code" }) },
    { src: "terminal-codex", name: t("terminalLabel", { name: "Codex" }) },
    { src: `${language}/chat-claude`, name: t("chatLabel", { name: "Claude" }) },
    { src: `${language}/chat-codex`, name: t("chatLabel", { name: "Codex" }) },
    { src: "browser", name: t("browserLabel") },
    { src: `${language}/tabs`, name: t("tabsLabel"), themed: true },
  ];

  const linkClass =
    "underline underline-offset-2 decoration-link-underline hover:decoration-foreground transition-colors";

  const features = [
    ["realtimeSync", "realtimeSyncDesc"],
    ["byoNetwork", "byoNetworkDesc"],
    ["verticalTabs", "verticalTabsDesc"],
    ["notifications", "notificationsDesc"],
    ["keyboard", "keyboardDesc"],
    ["native", "nativeDesc"],
  ] as const;

  return (
    <div className="min-h-screen">
      <SiteHeader hideLogo />

      <main className="w-full max-w-2xl mx-auto px-6 py-16 sm:py-24">
        {/* Header */}
        <div className="flex items-center gap-4 mb-10" data-dev="ios-header">
          <BrandLogoLink className="shrink-0">
            <img
              src="/logo.png"
              alt="cmux icon"
              width={48}
              height={48}
              className="rounded-xl"
            />
          </BrandLogoLink>
          <h1 className="text-2xl font-semibold tracking-tight">
            {t("title")}
          </h1>
        </div>

        {/* Tagline */}
        <p className="text-lg leading-relaxed mb-3 text-foreground">
          {t("tagline")}
        </p>
        <p className="text-base text-muted" style={{ lineHeight: 1.5 }}>
          {t("subtitle")}
        </p>

        {/* CTA */}
        <div
          className="flex flex-wrap items-center gap-3"
          data-dev="ios-cta"
          style={{ marginTop: 21, marginBottom: 16 }}
        >
          <a
            href={APP_STORE_URL}
            className={`${ctaButtonBase} ${ctaButtonDefaultSize}`}
            style={ctaButtonStyle}
          >
            <AppleMark size={19} />
            {common("download")}
          </a>
          <GitHubButton />
        </div>

        {/* Phone */}
        <div
          data-dev="ios-screenshot"
          className="my-14 grid grid-cols-2 gap-4 sm:gap-6"
        >
          <PhoneShot src={`${language}/chief`} alt={t("chiefAlt")} hero themed />
          <PhoneShot src={`${language}/workspaces`} alt={t("workspacesAlt")} hero themed delay={90} />
        </div>

        {/* Gallery */}
        <section data-dev="ios-gallery" className="-mx-6 sm:mx-0 my-14">
          <h2 className="text-xs font-medium text-muted tracking-tight mb-5 text-center">
            {t("galleryTitle")}
          </h2>
          <div className="grid grid-cols-1 sm:grid-cols-2 gap-4 sm:gap-6 px-6 sm:px-0">
            {gallery.map(({ src, name, themed }, i) => (
              <figure key={src} className="m-0">
                <PhoneShot
                  src={src}
                  themed={themed}
                  alt={t("galleryItemAlt", { name })}
                  delay={(i % 2) * 90}
                />
                <figcaption className="mt-2.5 text-center text-xs text-muted">
                  {name}
                </figcaption>
              </figure>
            ))}
          </div>
        </section>

        {/* Features */}
        <section data-dev="ios-features" style={{ paddingBottom: 15 }}>
          <h2 className="text-xs font-medium text-muted tracking-tight mb-3">
            {t("features")}
          </h2>
          <ul
            className="space-y-3 text-[15px]"
            style={{ lineHeight: 1.275 }}
          >
            {features.map(([title, desc]) => (
              <li key={title} className="flex gap-3">
                <span className="text-muted shrink-0">-</span>
                <span>
                  <strong className="font-medium">{t(title)}</strong>
                  <span className="text-muted">{t(desc)}</span>
                </span>
              </li>
            ))}
          </ul>
        </section>

        {/* How it works */}
        <section data-dev="ios-how" className="mt-8">
          <h2 className="text-xs font-medium text-muted tracking-tight mb-3">
            {t("howTitle")}
          </h2>
          <p className="text-[15px] text-muted" style={{ lineHeight: 1.5 }}>
            {t("howBody")}
          </p>
        </section>

        {/* Bottom CTA */}
        <div
          className="flex flex-wrap items-center justify-center gap-3 mt-12"
          data-dev="ios-cta-bottom"
        >
          <a
            href={APP_STORE_URL}
            className={`${ctaButtonBase} ${ctaButtonDefaultSize}`}
            style={ctaButtonStyle}
          >
            <AppleMark size={19} />
            {common("download")}
          </a>
          <GitHubButton location="ios-bottom" />
        </div>

        {/* Bottom links */}
        <div className="flex justify-center gap-4 mt-6">
          <Link href="/docs/ios" className={`text-sm text-muted hover:text-foreground transition-colors ${linkClass}`}>
            {t("ctaDocs")}
          </Link>
          <Link href="/" className={`text-sm text-muted hover:text-foreground transition-colors ${linkClass}`}>
            {t("backToMac")}
          </Link>
        </div>
      </main>
    </div>
  );
}
