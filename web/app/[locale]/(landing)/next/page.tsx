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
import { DownloadButton } from "@/app/[locale]/components/download-button";
import { GitHubButton } from "@/app/[locale]/components/github-button";
import { NextShot } from "./next-shot";
import { LiveDemo } from "./live-demo/live-demo";
import { DemoSlides } from "./demo-slides";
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

// Each demo is a real capture of cmux NEXT NIGHTLY (light and dark) from the
// fleet capture rig; `shot` is the file stem under /public/next.
const DEMOS = [
  { key: "browser", shot: "browser" },
  // Real use, from the team's own screenshots: agents beside their terminals,
  // a chat beside the diff it makes, and the New Tab box.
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

/** Every tag a FAQ answer may use. */
const faqTags = {
  code: (chunks: ReactNode) => (
    <code className="text-xs bg-code-bg px-1.5 py-0.5 rounded">{chunks}</code>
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

function SectionTitle({ children }: { children: ReactNode }) {
  return (
    <h2 className="text-xs font-medium text-muted tracking-tight mb-3">{children}</h2>
  );
}

function Bullets({ items }: { items: { key: string; title: string; body: string }[] }) {
  return (
    <ul className="space-y-3 text-[15px]" style={{ lineHeight: 1.275 }}>
      {items.map(({ key, title, body }) => (
        <li key={key} className="flex gap-3">
          <span className="text-muted shrink-0">-</span>
          <span>
            <strong className="font-medium">{title}</strong>{" "}
            <span className="text-muted">{body}</span>
          </span>
        </li>
      ))}
    </ul>
  );
}

/**
 * cmux NEXT landing page, the home page of the cmux NEXT copy of the site
 * (app/lib/next-edition.ts). It keeps the cmux.com home page layout (one text
 * column, bullet one-liners, wide product shots) and leads with the pitch,
 * the open-source multiplexer for agentic work: what it brings together, why
 * it is not an OS, then layout, notification rings and programmability.
 */
export default function NextLandingPage() {
  const t = useTranslations("next");
  const locale = useLocale();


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
    <div className="min-h-screen overflow-x-clip">
      <script
        type="application/ld+json"
        dangerouslySetInnerHTML={{
          __html: JSON.stringify(faqJsonLd).replace(/</g, "\\u003c"),
        }}
      />
      <SiteHeader section={nextEditionShortName()} edition="next" />

      <main className="w-full max-w-2xl mx-auto px-6 py-16 sm:py-24">
        <div className="flex items-center gap-4 mb-10">
          <img
            src="/logo.png"
            // Decorative: the heading beside it already names the app.
            alt=""
            width={48}
            height={48}
            className="rounded-xl"
          />
          <h1 className="text-2xl font-semibold tracking-tight">{`cmux ${nextEditionShortName()}`}</h1>
        </div>

        {/* English cycles the blank in "The open-source ___ multiplexer for
            agentic work." through the c-words; other locales keep the static
            tagline until they have their own word list. */}
        {locale === "en" ? (
          <CyclingTagline
            className="text-lg leading-relaxed mb-3 text-foreground"
            label={t("landing.tagline")}
            before={t("landing.taglineCycle.before")}
            after={t("landing.taglineCycle.after")}
            words={t.raw("landing.taglineCycle.words") as string[]}
          />
        ) : (
          <p className="text-lg leading-relaxed mb-3 text-foreground text-balance">
            {t("landing.tagline")}
          </p>
        )}
        <p
          className="text-base text-muted text-pretty lg:-mr-32 xl:-mr-48"
          style={{ lineHeight: 1.5 }}
        >
          {t("landing.subtitle")}
        </p>

        <div
          className="flex flex-wrap items-center gap-3"
          style={{ marginTop: 21, marginBottom: 10 }}
        >
          <DownloadButton location="next-hero" macHref={CMUX_NEXT_DOWNLOAD_PATH} />
          <GitHubButton location="next" />
        </div>
        <p className="text-[13px] text-muted mb-4">
          {t("landing.requirements")} ·{" "}
          <Link href={nextEditionHref("/docs")} className={linkClass}>
            {t("landing.docsLink")}
          </Link>
        </p>

        {/* Wide live demo: bleeds past the text column like the home page
            screenshot, capped at the capture's native 1100px width. It is
            the hero capture, drawn live and animated; without JavaScript the
            capture itself shows. */}
        <div className="mt-10 mb-12 relative left-1/2 -translate-x-1/2 w-[min(1100px,100vw_-_3rem)]">
          <LiveDemo label={withNextEditionName(t("landing.heroAlt"))} />
          <noscript>
            <div className="absolute inset-0">
              <NextShot name="hero" alt={withNextEditionName(t("landing.heroAlt"))} eager />
            </div>
          </noscript>
        </div>

        {/* Features: one line each, like the cmux home page's list. Each body
            carries its locale's separator (": " in English). */}
        <section className="mb-10">
          <SectionTitle>{t("landing.oneApp.title")}</SectionTitle>
          <ul className="space-y-3 text-[15px]" style={{ lineHeight: 1.275 }}>
            {ONE_APP.map((key) => (
              <li key={key} className="flex gap-3">
                <span className="text-muted shrink-0">-</span>
                <span>
                  <strong className="font-medium">{t(`landing.oneApp.items.${key}.title`)}</strong>
                  <span className="text-muted">{t(`landing.oneApp.items.${key}.body`)}</span>
                </span>
              </li>
            ))}
          </ul>
        </section>

        <section className="mb-10">
          <SectionTitle>{t("landing.notAnOs.title")}</SectionTitle>
          <p className="text-[15px]" style={{ lineHeight: 1.5 }}>
            {t("landing.notAnOs.body")}
          </p>
        </section>

        <section className="mb-12">
          <SectionTitle>{t("landing.layout.title")}</SectionTitle>
          <Bullets
            items={LAYOUT.map((key) => ({
              key,
              title: t(`landing.layout.items.${key}.title`),
              body: t(`landing.layout.items.${key}.body`),
            }))}
          />
        </section>

        <section className="mb-16">
          <DemoSlides
            title={<SectionTitle>{t("landing.demosTitle")}</SectionTitle>}
            previousLabel={t("landing.demosPrevious")}
            nextLabel={t("landing.demosNext")}
          >
            {DEMOS.map(({ key, shot }) => (
              <figure key={key}>
                <NextShot name={shot} alt={t(`landing.demos.${key}.alt`)} />
                <figcaption className="mt-3 text-[15px] text-muted">
                  {t(`landing.demos.${key}.caption`)}
                </figcaption>
              </figure>
            ))}
          </DemoSlides>
        </section>

        <section className="mb-10">
          <SectionTitle>{t("landing.rings.title")}</SectionTitle>
          <p className="text-[15px] mb-3" style={{ lineHeight: 1.5 }}>
            {t("landing.rings.body")}
          </p>
          <ul className="space-y-2 text-[15px] text-muted" style={{ lineHeight: 1.4 }}>
            {RINGS.map((key) => (
              <li key={key} className="flex gap-3">
                <span className="shrink-0">-</span>
                <span>{t(`landing.rings.items.${key}`)}</span>
              </li>
            ))}
          </ul>
        </section>

        <section className="mb-10">
          <SectionTitle>{t("landing.programmable.title")}</SectionTitle>
          <Bullets
            items={PROGRAMMABLE.map((key) => ({
              key,
              title: t(`landing.programmable.items.${key}.title`),
              body: t(`landing.programmable.items.${key}.body`),
            }))}
          />
        </section>

        <section className="mb-12">
          <SectionTitle>{withNextEditionName(t("landing.featuresTitle"))}</SectionTitle>
          <ul className="grid gap-x-8 gap-y-3 text-[14px] sm:grid-cols-2" style={{ lineHeight: 1.35 }}>
            {MORE.map((key) => (
              <li key={key}>
                <strong className="font-medium">{t(`landing.features.${key}.title`)}</strong>{" "}
                <span className="text-muted">{t(`landing.features.${key}.body`)}</span>
              </li>
            ))}
          </ul>
        </section>

        <section id="faq" className="mb-12">
          <SectionTitle>{t("landing.faqTitle")}</SectionTitle>
          <div className="space-y-5 text-[15px]" style={{ lineHeight: 1.5 }}>
            {FAQ.map((key) => (
              <div key={key}>
                <p className="font-medium mb-1">{withNextEditionName(t(`landing.faq.${key}.q`))}</p>
                <p className="text-muted">{t.rich(`landing.faq.${key}.a`, faqTags)}</p>
              </div>
            ))}
          </div>
        </section>

        <section id="download" className="mb-10">
          <SectionTitle>{t("landing.nightlyTitle")}</SectionTitle>
          <div className="space-y-3 text-[15px] text-muted" style={{ lineHeight: 1.5 }}>
            <p>{t("landing.nightlyBody")}</p>
            <p>{t("description")}</p>
            <p>
              {t.rich("warning", {
                githubLink: faqTags.issuesLink,
                discordLink: faqTags.discordLink,
              })}
            </p>
          </div>
        </section>

        <div className="flex flex-wrap items-center justify-center gap-3 mt-12">
          <DownloadButton location="next-bottom" macHref={CMUX_NEXT_DOWNLOAD_PATH} />
        </div>
      </main>
    </div>
  );
}
