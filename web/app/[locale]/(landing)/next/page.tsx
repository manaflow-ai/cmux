import type { ReactNode } from "react";
import { useLocale, useTranslations } from "next-intl";
import { getTranslations } from "next-intl/server";
import { CMUX_NEXT_DOWNLOAD_PATH } from "@/app/lib/nightly-downloads";
import { PRO_CHECKOUT_URL } from "@/app/lib/billing";
import {
  nextEditionHref,
  nextEditionLaunched,
  nextEditionShortName,
  withNextEditionName,
} from "@/app/lib/next-edition";
import { Link } from "@/i18n/navigation";
import { buildAlternates, openGraphDefaults, twitterSummary } from "@/i18n/seo";
import { SiteHeader } from "@/app/[locale]/components/site-header";
import { AppleMark } from "@/app/[locale]/components/apple-mark";
import { GitHubButton } from "@/app/[locale]/components/github-button";
import { NextShot } from "./next-shot";
import { LiveDemo } from "./live-demo/live-demo";
import {
  ClaudeMark,
  GeminiMark,
  OpenAIMark,
  OpenCodeMark,
} from "./live-demo/brand-marks";
import { DemoSlides } from "./demo-slides";
import { FeatureShowcases } from "./feature-showcases";
import { UseCasesBand } from "./use-cases-band";
import "./next-landing.css";
import { CyclingTagline } from "./cycling-tagline";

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
      ...openGraphDefaults(locale, "website"),
      title,
      description,
      url: alternates.canonical,
      images: [
        {
          url: "/next/hero-dark.webp",
          width: 1100,
          height: 720,
          alt: withNextEditionName(t("landing.heroAlt")),
        },
      ],
    },
    twitter: twitterSummary(locale, title, description),
    // The cmux NEXT copy of the site stays out of search until it ships
    // (app/lib/next-edition.ts).
    ...(nextEditionLaunched ? {} : { robots: { index: false, follow: true } }),
  };
}

// The order follows the pitch, "the open-source multiplexer for agentic
// work": a short list of what is new in cmux NEXT (Chief, agent chats, the
// browser and computer use, columns, machines, sessions, the iPhone app, open
// source), why it is a multiplexer and not an OS, then the layout details,
// notification rings and programmability; everything else is one line near
// the bottom.
const ONE_APP = [
  "chief",
  "agents",
  "chromium",
  "browserUse",
  "computerUse",
  "columns",
  "machines",
  "sessions",
  "phone",
  "open",
] as const;

const LAYOUT = [
  "workspaces",
  "tabs",
  "scroll",
  "splits",
  "screens",
  "spaces",
  "groups",
  "docks",
  "templates",
] as const;

const RINGS = ["jump", "any", "clear"] as const;
const PROGRAMMABLE = ["cli", "socket", "mcp", "scripts", "config"] as const;
const MORE = [
  "home",
  "floating",
  "search",
  "history",
  "sidebar",
] as const;

const DEMOS = [
  { key: "browser", shot: "browser" },
  { key: "agentsSide", shot: "agents-side" },
  { key: "diff", shot: "diff" },
  { key: "newTab", shot: "newtab" },
  { key: "screens", shot: "screens" },
  { key: "groups", shot: "groups" },
  { key: "spaces", shot: "spaces" },
  { key: "rings", shot: "rings" },
  { key: "docked", shot: "docked" },
  { key: "palette", shot: "palette" },
] as const;

const FAQ = [
  "whatIs",
  "os",
  "ghostty",
  "browser",
  "layout",
  "platform",
  "agents",
  "orchestration",
  "notifications",
  "scriptable",
  "remote",
  "sessions",
  "shortcuts",
  "customize",
  "tmux",
  "skills",
  "classic",
  "free",
  "ios",
  "support",
  "feature",
] as const;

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
    <svg width="17" height="17" viewBox="0 0 135.47 135.47" aria-hidden="true">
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

function HeroSubtitle({ subtitle }: { subtitle: string }) {
  if (subtitle !== ENGLISH_SUBTITLE) {
    return <p className="next-subtitle text-pretty">{subtitle}</p>;
  }
  return (
    <p className="next-subtitle">
      Ghostty{" "}
      <span className="next-chip next-chip-ghostty next-chip-tilt-l" aria-hidden="true">
        <img
          src="/next/live/ghostty-icon.png"
          alt=""
          width={31}
          height={31}
          className="next-chip-ghostty-img"
          draggable={false}
        />
      </span>{" "}
      terminals, agent chats{" "}
      <span className="next-chip-stack" aria-hidden="true">
        <span className="next-chip next-chip-tilt-l">
          <ClaudeMark size={14} />
        </span>
        <span className="next-chip next-chip-tilt-s">
          <OpenAIMark size={14} className="text-foreground" />
        </span>
        <span className="next-chip next-chip-tilt-r">
          <GeminiMark size={14} idSuffix="hero" />
        </span>
        <span className="next-chip next-chip-tilt-s">
          <OpenCodeMark size={12} className="text-foreground" />
        </span>
      </span>
      , and Chromium{" "}
      <span className="next-chip next-chip-chromium next-chip-tilt-r" aria-hidden="true">
        <BrowserChipIcon />
      </span>{" "}
      browsers in one app with Chief coordinating it all. Vertical tabs, notification rings
      when agents need attention, split panes, and a CLI for programmability.
    </p>
  );
}

function SectionBand({
  id,
  title,
  children,
}: {
  id?: string;
  title: ReactNode;
  children: ReactNode;
}) {
  return (
    <section id={id} className="next-band next-band-grid">
      <div className="next-band-aside">
        <h2 className="next-band-title">{title}</h2>
      </div>
      <div className="min-w-0">{children}</div>
    </section>
  );
}

function EditorialGrid({
  items,
}: {
  items: { key: string; title: string; body: string }[];
}) {
  return (
    <ul className="next-editorial-grid">
      {items.map(({ key, title, body }) => (
        <li key={key} className="next-editorial-item">
          <strong className="next-editorial-heading">{title}</strong>
          <p className="next-editorial-body">{body}</p>
        </li>
      ))}
    </ul>
  );
}

/**
 * cmux NEXT landing page, the home page of the cmux NEXT copy of the site
 * (app/lib/next-edition.ts): the #78178 editorial layout (hero with the
 * interactive window, feature showcases with real recordings, section bands)
 * carrying the "open-source multiplexer for agentic work" copy.
 */
export default function NextLandingPage() {
  const t = useTranslations("next");
  const locale = useLocale();
  const tagline = t("landing.tagline");
  const subtitle = t("landing.subtitle");

  const downloadCta = (
    <a href={CMUX_NEXT_DOWNLOAD_PATH} className="next-cta-primary">
      <AppleMark />
      <span>{t("download")}</span>
    </a>
  );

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

  return (
    <div className="next-page min-h-screen overflow-x-clip bg-background text-foreground">
      <script
        type="application/ld+json"
        dangerouslySetInnerHTML={{
          __html: JSON.stringify(faqJsonLd).replace(/</g, "\\u003c"),
        }}
      />
      <SiteHeader section={nextEditionShortName()} edition="next" editorial />

      <main className="next-frame">
        {/* Editorial centered hero matched to Radius's restraint & breathing room */}
        <section className="next-hero">
          <div className="next-hero-copy">
            {/* English cycles the blank in "The open-source ___ multiplexer
                for agentic work." through the c-words; other locales keep
                the static tagline until they have their own word list. */}
            <h1 className="next-h1">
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

            <HeroSubtitle subtitle={subtitle} />

            <div className="next-hero-actions">{downloadCta}</div>

            <p className="next-hero-meta">
              <span className="text-foreground/85 font-medium">{t("landing.requirements")}</span>
              {" · "}
              <Link href={nextEditionHref("/docs")} className={linkClass}>
                {t("landing.docsLink")}
              </Link>
            </p>
          </div>

          {/* Scenic Bierstadt painterly stage framing the interactive, animated cmux NEXT window */}
          <div className="next-hero-stage">
            <div className="next-hero-art" aria-hidden="true" />
            <div className="next-hero-art-bottom" aria-hidden="true" />
            <div className="next-hero-window-wrap">
              <LiveDemo label={withNextEditionName(t("landing.heroAlt"))} />
              <noscript>
                <div className="absolute inset-0">
                  <NextShot name="hero" alt={withNextEditionName(t("landing.heroAlt"))} eager />
                </div>
              </noscript>
            </div>
          </div>
        </section>

        <FeatureShowcases />

        <UseCasesBand />

        {/* Features: one line each. Each body carries its locale's separator
            (": " in English), so title and body run together. */}
        <SectionBand title={t("landing.oneApp.title")}>
          <ul className="space-y-3 text-[15px]" style={{ lineHeight: 1.4 }}>
            {ONE_APP.map((key) => (
              <li key={key}>
                <strong className="font-medium text-foreground">
                  {t(`landing.oneApp.items.${key}.title`)}
                </strong>
                <span className="text-muted">{t(`landing.oneApp.items.${key}.body`)}</span>
              </li>
            ))}
          </ul>
        </SectionBand>

        <SectionBand title={t("landing.notAnOs.title")}>
          <p className="next-editorial-body text-[15px]" style={{ lineHeight: 1.5 }}>
            {t("landing.notAnOs.body")}
          </p>
        </SectionBand>

        <SectionBand title={t("landing.layout.title")}>
          <EditorialGrid
            items={LAYOUT.map((key) => ({
              key,
              title: t(`landing.layout.items.${key}.title`),
              body: t(`landing.layout.items.${key}.body`),
            }))}
          />
        </SectionBand>

        <section className="next-band py-16 sm:py-20">
          <DemoSlides
            title={<h2 className="next-band-title">{t("landing.demosTitle")}</h2>}
            previousLabel={t("landing.demosPrevious")}
            nextLabel={t("landing.demosNext")}
          >
            {DEMOS.map(({ key, shot }) => (
              <figure key={key}>
                <div className="next-shot-mat">
                  <NextShot name={shot} alt={t(`landing.demos.${key}.alt`)} />
                </div>
                <figcaption className="mt-3.5 text-[14.5px] leading-[1.5] text-muted">
                  {t(`landing.demos.${key}.caption`)}
                </figcaption>
              </figure>
            ))}
          </DemoSlides>
        </section>

        <SectionBand title={t("landing.rings.title")}>
          <p className="max-w-[60ch] text-[15.5px] leading-[1.6] text-foreground/90 text-pretty">
            {t("landing.rings.body")}
          </p>
          <ul className="next-rings-grid">
            {RINGS.map((key) => (
              <li key={key} className="next-ring-card">
                <p className="next-editorial-body">{t(`landing.rings.items.${key}`)}</p>
              </li>
            ))}
          </ul>
        </SectionBand>

        <SectionBand title={t("landing.programmable.title")}>
          <EditorialGrid
            items={PROGRAMMABLE.map((key) => ({
              key,
              title: t(`landing.programmable.items.${key}.title`),
              body: t(`landing.programmable.items.${key}.body`),
            }))}
          />
        </SectionBand>

        <SectionBand title={withNextEditionName(t("landing.featuresTitle"))}>
          <EditorialGrid
            items={MORE.map((key) => ({
              key,
              title: t(`landing.features.${key}.title`),
              body: t(`landing.features.${key}.body`),
            }))}
          />
        </SectionBand>

        <SectionBand id="faq" title={t("landing.faqTitle")}>
          <dl className="next-faq-list">
            {FAQ.map((key) => (
              <div key={key} className="next-faq-row">
                <dt className="next-faq-q">
                  {withNextEditionName(t(`landing.faq.${key}.q`))}
                </dt>
                <dd className="next-faq-a">{t.rich(`landing.faq.${key}.a`, faqTags)}</dd>
              </div>
            ))}
          </dl>
        </SectionBand>

        <section
          id="download"
          className="next-band px-6 py-16 sm:px-10 sm:py-20"
        >
          <div className="mx-auto flex max-w-[640px] flex-col items-center text-center">
            <img
              src="/logo.png"
              alt=""
              width={52}
              height={52}
              className="mb-4 rounded-xl shadow-[0_2px_10px_rgba(0,0,0,0.16)]"
            />
            <h2 className="text-[24px] font-semibold tracking-[-0.03em] text-foreground">
              {`cmux ${nextEditionShortName()}`}
            </h2>
            <p className="mt-1 text-xs font-medium uppercase tracking-[0.08em] text-muted">
              {t("landing.nightlyTitle")}
            </p>
            <div className="mt-5 space-y-2.5 text-[14.5px] leading-[1.6] text-muted text-pretty">
              <p>{t("landing.nightlyBody")}</p>
              <p>{t("description")}</p>
              <p>
                {t.rich("warning", {
                  githubLink: faqTags.issuesLink,
                  discordLink: faqTags.discordLink,
                })}
              </p>
            </div>
            <p className="mt-4 text-[12.5px] text-muted">{t("landing.requirements")}</p>
            <div className="mt-7 flex flex-wrap items-center justify-center gap-3">
              {downloadCta}
              <GitHubButton location="next" />
            </div>
          </div>
        </section>
      </main>
    </div>
  );
}
