import type { ReactNode } from "react";
import Image from "next/image";
import { useLocale, useTranslations } from "next-intl";
import { getTranslations } from "next-intl/server";
import { PRO_CHECKOUT_URL } from "@/app/lib/billing";
import {
  classicEditionHref,
  nextEditionHref,
  nextEditionLaunched,
  withNextEditionName,
} from "@/app/lib/next-edition";
import { Link } from "@/i18n/navigation";
import { buildAlternates, nextOpenGraphDefaults, nextTwitterSummary } from "@/i18n/seo";
import { crossEditionHref } from "@/app/[locale]/components/site-hrefs";
import { SiteHeader } from "@/app/[locale]/components/site-header";
import { BrandLogoLink } from "@/app/[locale]/components/brand-logo-link";
import { DownloadButton } from "@/app/[locale]/components/download-button";
import { GitHubButton } from "@/app/[locale]/components/github-button";
import { AppleMark } from "@/app/[locale]/components/apple-mark";
import {
  ctaButtonBase,
  ctaButtonDefaultSize,
  ctaButtonStyle,
} from "@/app/[locale]/components/cta-styles";
import { MacBuildLinks } from "@/app/[locale]/components/mac-build-links";
import { WaitlistCallout } from "@/app/[locale]/components/waitlist-callout";
import { CommunitySection } from "@/app/[locale]/components/community-section";
import iosChiefDark from "@/app/[locale]/(landing)/assets/ios-101-chief-dark.png";
import iosChiefLight from "@/app/[locale]/(landing)/assets/ios-101-chief-light.png";
import iosClaudeLight from "@/app/[locale]/(landing)/assets/ios-101-claude-light.png";
import iosCodexDark from "@/app/[locale]/(landing)/assets/ios-101-codex-dark.png";
import { CyclingTagline } from "./cycling-tagline";
import {
  ClaudeMark,
  GeminiMark,
  OpenAIMark,
  OpenCodeMark,
} from "./live-demo/brand-marks";
import { LiveDemo } from "./live-demo/live-demo";
import { NextShot } from "./next-shot";
import "./next-landing.css";

export async function generateMetadata({
  params,
}: {
  params: Promise<{ locale: string }>;
}) {
  const { locale } = await params;
  const t = await getTranslations({ locale, namespace: "next" });
  const alternates = buildAlternates(locale, nextEditionHref("/"));
  const title = withNextEditionName(t("metaTitle"));
  const description = withNextEditionName(t("metaDescription"));
  return {
    title,
    description,
    alternates,
    openGraph: {
      ...nextOpenGraphDefaults(title, "website"),
      title,
      description,
      url: alternates.canonical,
    },
    twitter: nextTwitterSummary(title, description, title),
    // The cmux NEXT copy of the site stays out of search until it ships
    // (app/lib/next-edition.ts).
    ...(nextEditionLaunched ? {} : { robots: { index: false, follow: true } }),
  };
}

const FAQ = [
  "whatIs",
  "ghostty",
  "browser",
  "orchestration",
  "agents",
  "notifications",
  "scriptable",
  "os",
  "layout",
  "platform",
  "remote",
  "sessions",
  "shortcuts",
  "customize",
  "tmux",
  "skills",
  "free",
  "ios",
  "support",
  "feature",
] as const;

// The FAQ shows its first questions; the rest open under "More questions".
const FAQ_SHOWN = 7;

const IOS_APP_STORE_URL = "https://apps.apple.com/us/app/cmux/id6783338052";

const linkClass =
  "underline underline-offset-2 decoration-link-underline hover:decoration-foreground transition-colors";

function external(href: string) {
  return function ExternalLink(chunks: ReactNode) {
    return (
      <a href={href} target="_blank" rel="noopener noreferrer" className={linkClass}>
        {chunks}
      </a>
    );
  };
}

function internal(href: string) {
  return function InternalLink(chunks: ReactNode) {
    return (
      <Link href={href} className={linkClass}>
        {chunks}
      </Link>
    );
  };
}

const faqTags = {
  code: (chunks: ReactNode) => (
    <code className="text-xs bg-code-bg px-1.5 py-0.5 rounded font-mono">{chunks}</code>
  ),
  ghosttyLink: external("https://github.com/ghostty-org/ghostty"),
  layoutLink: internal(nextEditionHref("/docs/layout")),
  notificationsLink: internal(nextEditionHref("/docs/notifications")),
  cliLink: internal(nextEditionHref("/docs/cli")),
  shortcutsLink: internal(nextEditionHref("/docs/keyboard-shortcuts")),
  skillsLink: external("https://github.com/manaflow-ai/cmux-skills"),
  githubLink: external("https://github.com/manaflow-ai/cmux"),
  proLink: (chunks: ReactNode) => (
    <a href={PRO_CHECKOUT_URL} className={linkClass}>
      {chunks}
    </a>
  ),
  issuesLink: external("https://github.com/manaflow-ai/cmux/issues"),
  prLink: external("https://github.com/manaflow-ai/cmux/pulls"),
  discordLink: external("https://discord.gg/xsgFEVrWCZ"),
  mailLink: (chunks: ReactNode) => (
    <a
      href="mailto:founders@cmux.com?subject=%5Bcmux%20NEXT%20feedback%5D"
      className={linkClass}
    >
      {chunks}
    </a>
  ),
};

function BrowserChipIcon() {
  return (
    <svg width="13" height="13" viewBox="0 0 135.47 135.47" aria-hidden="true">
      <path
        d="m67.733 67.733 29.33 16.933-29.33 50.8c37.408 0 67.733-30.325 67.733-67.733 0-12.341-3.3168-23.901-9.0837-33.867h-58.65z"
        fill="#afccf9"
      />
      <path
        d="m67.733-1e-6c-25.07 0-46.942 13.63-58.654 33.875l29.324 50.792 29.33-16.933v-33.867h58.65c-11.714-20.24-33.583-33.867-58.65-33.867z"
        fill="#1767d1"
      />
      <path
        d="m0 67.733c0 37.408 30.324 67.733 67.733 67.733l29.33-50.8-29.33-16.933-29.33 16.933-29.324-50.792c-5.7637 9.9632-9.0794 21.519-9.0794 33.858"
        fill="#679ef5"
      />
      <path
        d="m101.6 67.733c0 18.704-15.163 33.867-33.867 33.867-18.704 0-33.867-15.163-33.867-33.867s15.163-33.867 33.867-33.867c18.704 0 33.867 15.163 33.867 33.867"
        fill="#fff"
      />
      <path
        d="m95.25 67.733c0 15.197-12.32 27.517-27.517 27.517-15.197 0-27.517-12.32-27.517-27.517 0-15.197 12.32-27.517 27.517-27.517 15.197 0 27.517 12.32 27.517 27.517"
        fill="#1a74e7"
      />
    </svg>
  );
}

// The English subtitle as written in en.json, drawn with app-icon chips
// beside "Ghostty", "agent chats" and "Chromium". Any other text (another
// locale, or edited English copy) renders as plain text.
const ENGLISH_SUBTITLE =
  "Ghostty terminals, agent chats, and Chromium browsers in one app with Chief coordinating it all. Vertical tabs, notification rings when agents need attention, split panes, and a CLI for programmability.";

function HeroSubtitle({ subtitle, className }: { subtitle: string; className: string }) {
  if (subtitle !== ENGLISH_SUBTITLE) {
    return <p className={className}>{subtitle}</p>;
  }
  return (
    <p className={className}>
      Ghostty{" "}
      <ChipLink href="https://github.com/ghostty-org/ghostty" label="Ghostty" className="next-chip-ghostty next-chip-tilt-l">
        <img
          src="/next/live/ghostty-icon.png"
          alt=""
          width={18}
          height={18}
          className="next-chip-ghostty-img"
          draggable={false}
        />
      </ChipLink>{" "}
      terminals, agent chats{" "}
      <span className="next-chip-stack">
        <ChipLink href="https://www.claude.com/product/claude-code" label="Claude Code" className="next-chip-tilt-l">
          <ClaudeMark size={11} />
        </ChipLink>
        <ChipLink href="https://openai.com/codex/" label="Codex" className="next-chip-tilt-s">
          <OpenAIMark size={11} className="text-foreground" />
        </ChipLink>
        <ChipLink href="https://github.com/google-gemini/gemini-cli" label="Gemini CLI" className="next-chip-tilt-r">
          <GeminiMark size={11} idSuffix="hero" />
        </ChipLink>
        <ChipLink href="https://opencode.ai" label="OpenCode" className="next-chip-tilt-s">
          <OpenCodeMark size={9} className="text-foreground" />
        </ChipLink>
      </span>
      , and Chromium{" "}
      <ChipLink href="https://www.chromium.org" label="Chromium" className="next-chip-chromium next-chip-tilt-r">
        <BrowserChipIcon />
      </ChipLink>{" "}
      browsers in one app with Chief coordinating it all. Vertical tabs, notification rings
      when agents need attention, split panes, and a{" "}
      <Link href={nextEditionHref("/docs/cli")} className={linkClass}>
        CLI
      </Link>{" "}
      for programmability.
    </p>
  );
}

/** A hero app-icon chip that links to the app it shows. */
function ChipLink({
  href,
  label,
  className,
  children,
}: {
  href: string;
  label: string;
  className: string;
  children: ReactNode;
}) {
  return (
    <a
      href={href}
      target="_blank"
      rel="noopener noreferrer"
      aria-label={label}
      title={label}
      className={`next-chip next-chip-link ${className}`}
    >
      {children}
    </a>
  );
}

/**
 * cmux NEXT landing page, the home page of the cmux NEXT copy of the site
 * (app/lib/next-edition.ts), laid out like the cmux.com home page: a narrow
 * text column (name, tagline, subtitle with app icons, download), then the
 * interactive cmux NEXT tour and real recordings on painted desktops that
 * bleed wider than it, each beside the features it shows, then the FAQ and
 * the download buttons again.
 */
export default function NextLandingPage() {
  const t = useTranslations("next");
  const tc = useTranslations("common");
  const tIos = useTranslations("ios");
  const locale = useLocale();
  const tagline = t("landing.tagline");

  const iosHighlights = [
    ["realtimeSync", "realtimeSyncDesc"],
    ["notifications", "notificationsDesc"],
    ["byoNetwork", "byoNetworkDesc"],
  ] as const;

  const stripTags = (s: string) => s.replace(/<\/?[a-zA-Z]+>/g, "");
  const faqJsonLd = {
    "@context": "https://schema.org",
    "@type": "FAQPage",
    mainEntity: FAQ.map((key) => ({
      "@type": "Question",
      name: withNextEditionName(t(`landing.faq.${key}.q`)),
      acceptedAnswer: {
        "@type": "Answer",
        text: stripTags(t.raw(`landing.faq.${key}.a`) as string),
      },
    })),
  };

  const faqItem = (key: (typeof FAQ)[number]) => (
    <div key={key}>
      <dt className="mb-1 font-medium">{withNextEditionName(t(`landing.faq.${key}.q`))}</dt>
      <dd className="text-muted">{t.rich(`landing.faq.${key}.a`, faqTags)}</dd>
    </div>
  );

  const downloads = (location: string) => (
    <div className="flex flex-wrap items-center gap-3">
      <DownloadButton location={location} edition="next" />
      <GitHubButton location="next" />
    </div>
  );

  return (
    <div className="next-page min-h-screen overflow-x-clip">
      <script
        type="application/ld+json"
        dangerouslySetInnerHTML={{
          __html: JSON.stringify(faqJsonLd).replace(/</g, "\\u003c"),
        }}
      />
      {/* The same header as the cmux.com home page: the logo sits in the
          hero instead. */}
      <SiteHeader edition="next" hideLogo />

      <main className="mx-auto w-full max-w-2xl px-6 py-16 sm:py-24">
        <div className="mb-10 flex items-center gap-4" data-dev="header">
          <BrandLogoLink href={nextEditionHref("/")} className="shrink-0">
            <img src="/logo.png" alt="cmux icon" width={48} height={48} className="rounded-xl" />
          </BrandLogoLink>
          <p className="text-2xl font-semibold tracking-tight">cmux</p>
        </div>

        {/* English cycles the blank in "The open-source ___ multiplexer for
            agentic work." through the c-words; other locales keep the static
            tagline until they have their own word list. */}
        <h1 className="mb-3 text-lg leading-relaxed text-foreground">
          {locale === "en" ? (
            <CyclingTagline
              as="span"
              label={tagline}
              before={t("landing.taglineCycle.before")}
              after={t("landing.taglineCycle.after")}
              words={t.raw("landing.taglineCycle.words") as string[]}
            />
          ) : (
            tagline
          )}
        </h1>
        <HeroSubtitle
          subtitle={t("landing.subtitle")}
          className="text-base leading-normal text-muted text-pretty"
        />

        <div style={{ marginTop: 21, marginBottom: 10 }}>{downloads("next-hero")}</div>
        <MacBuildLinks
          edition="next"
          location="next-hero"
          className="mb-4"
          showActiveBuild={false}
        >
          {" · "}
          {/* The way back to classic cmux, mirroring the home page's "New: try cmux NEXT" line. */}
          {t.rich("landing.classicCallout", {
            link: (chunks) => (
              // A full page load: classic cmux is a different route tree, and a client
              // navigation across the two keeps the NEXT page mounted.
              <a href={crossEditionHref(locale, classicEditionHref("/"))} className={linkClass}>
                {chunks}
              </a>
            ),
          })}
        </MacBuildLinks>

        {/* The interactive cmux NEXT tour (#78178), directly on the page canvas. */}
        <div className="next-hero-stage mt-6">
          <div className="next-hero-window-wrap">
            <LiveDemo label={withNextEditionName(t("landing.heroAlt"))} />
            <noscript>
              <div className="absolute inset-0">
                <NextShot name="hero" alt={withNextEditionName(t("landing.heroAlt"))} eager />
              </div>
            </noscript>
          </div>
        </div>

        {/* iOS companion showcase on the open canvas, aligned with the hero window width. */}
        <section id="ios" aria-labelledby="next-ios-heading" className="next-ios-stage">
          <div className="next-ios-card">
            <div className="next-ios-copy">
              <Link
                href="/ios"
                className="w-fit text-xs font-medium tracking-tight text-muted transition-colors hover:text-foreground"
              >
                {tIos("title")}
              </Link>
              <h2
                id="next-ios-heading"
                className="mt-2 text-lg leading-relaxed text-foreground text-balance"
              >
                {tIos("tagline")}
              </h2>
              <p className="mt-3 text-[15px] leading-relaxed text-muted text-pretty">
                {tIos("subtitle")}
              </p>
              <ul className="mt-5 space-y-2.5 text-[14px] leading-snug">
                {iosHighlights.map(([title, desc]) => (
                  <li key={title} className="flex gap-2.5">
                    <span className="shrink-0 text-muted" aria-hidden="true">-</span>
                    <span>
                      <strong className="font-medium text-foreground">{tIos(title)}</strong>
                      <span className="text-muted">{tIos(desc)}</span>
                    </span>
                  </li>
                ))}
              </ul>
              <p className="mt-7 text-sm leading-relaxed">
                {tIos("macRequirement")}
              </p>
              <div className="mt-3 flex flex-wrap items-center">
                <a
                  href={IOS_APP_STORE_URL}
                  target="_blank"
                  rel="noopener noreferrer"
                  className={`${ctaButtonBase} ${ctaButtonDefaultSize} active:scale-[0.96] transition-[opacity,transform] duration-150`}
                  style={ctaButtonStyle}
                >
                  <AppleMark size={18} />
                  {tIos("ctaAppStore")}
                </a>
              </div>
            </div>

            <Link
              href="/ios"
              aria-label={tIos("title")}
              className="next-ios-visual group"
            >
              <div className="next-ios-phones">
                <div className="next-ios-phone is-back">
                  <Image
                    src={iosChiefLight}
                    alt={tIos("chiefAlt")}
                    width={1318}
                    height={2717}
                    sizes="(max-width: 640px) 44vw, 240px"
                    className="block h-auto w-full select-none dark:hidden"
                    draggable={false}
                  />
                  <Image
                    src={iosChiefDark}
                    alt={tIos("chiefAlt")}
                    width={1318}
                    height={2717}
                    sizes="(max-width: 640px) 44vw, 240px"
                    className="hidden h-auto w-full select-none dark:block"
                    draggable={false}
                  />
                </div>
                <div className="next-ios-phone is-front">
                  <Image
                    src={iosClaudeLight}
                    alt={tIos("galleryItemAlt", { name: "Claude" })}
                    width={1318}
                    height={2717}
                    sizes="(max-width: 640px) 46vw, 252px"
                    className="block h-auto w-full select-none dark:hidden"
                    draggable={false}
                  />
                  <Image
                    src={iosCodexDark}
                    alt={tIos("galleryItemAlt", { name: "Codex" })}
                    width={1318}
                    height={2717}
                    sizes="(max-width: 640px) 46vw, 252px"
                    className="hidden h-auto w-full select-none dark:block"
                    draggable={false}
                  />
                </div>
              </div>
            </Link>
          </div>
        </section>

        <section id="faq" className="mb-10 mt-10 sm:mt-14">
          <h2 className="mb-3 text-xs font-medium tracking-tight text-muted">
            {t("landing.faqTitle")}
          </h2>
          <dl className="space-y-5 text-[15px]" style={{ lineHeight: 1.5 }}>
            {FAQ.slice(0, FAQ_SHOWN).map(faqItem)}
          </dl>
          {/* The rest stay one click away, and in the FAQPage data above. */}
          <details className="next-faq-more mt-5">
            <summary className="cursor-pointer text-[15px] font-medium text-muted hover:text-foreground">
              {t("landing.faqMore")}
            </summary>
            <dl className="mt-5 space-y-5 text-[15px]" style={{ lineHeight: 1.5 }}>
              {FAQ.slice(FAQ_SHOWN).map(faqItem)}
            </dl>
          </details>
        </section>

        <CommunitySection
          className="mb-10 pt-8"
          fold={{ shown: 12, label: t("landing.communityMore") }}
        />

        {/* Bottom CTA, as on the home page. */}
        <div id="download" className="mt-12 flex flex-wrap items-center justify-center gap-3">
          <DownloadButton location="next-bottom" edition="next" />
          <GitHubButton />
        </div>
        <MacBuildLinks edition="next" location="next-bottom" className="mt-2.5 text-center" />
        <div className="mt-3 flex justify-center">
          <WaitlistCallout location="next-bottom" />
        </div>
        <div className="mt-6 flex justify-center gap-4">
          <Link
            href={nextEditionHref("/docs")}
            className="text-sm text-muted hover:text-foreground transition-colors underline underline-offset-2 decoration-link-underline hover:decoration-foreground"
          >
            {tc("readTheDocs")}
          </Link>
          <Link
            href="/docs/changelog"
            className="text-sm text-muted hover:text-foreground transition-colors underline underline-offset-2 decoration-link-underline hover:decoration-foreground"
          >
            {tc("viewChangelog")}
          </Link>
        </div>
      </main>
    </div>
  );
}
