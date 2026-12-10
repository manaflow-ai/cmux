import { describe, expect, mock, test } from "bun:test";
import { existsSync } from "node:fs";
import { renderToStaticMarkup } from "react-dom/server";
import { createTranslator } from "use-intl/core";
import { locales, type Locale } from "../i18n/routing";
import enMessages from "../messages/en.json";

type Messages = typeof enMessages;
const messagesByLocale = {} as Record<Locale, Messages>;
for (const locale of locales) {
  messagesByLocale[locale] = (await import(`../messages/${locale}.json`)).default as Messages;
}

let currentLocale: Locale = "en";

mock.module("next-intl", () => ({
  useLocale: () => currentLocale,
  useTranslations: (namespace: string) =>
    createTranslator({
      locale: currentLocale,
      messages: messagesByLocale[currentLocale],
      namespace: namespace as never,
    }),
}));

mock.module("next-intl/server", () => ({
  getTranslations: async ({ locale, namespace }: { locale: Locale; namespace: string }) =>
    createTranslator({ locale, messages: messagesByLocale[locale], namespace: namespace as never }),
}));

// The header is a client component with its own navigation hooks; the page
// contract under test is the body (icon, copy, download link).
mock.module("../app/[locale]/components/site-header", () => ({
  SiteHeader: ({ section }: { section: string }) => <header>{section}</header>,
}));

// The page links into the cmux NEXT docs; next-intl's navigation needs the
// request context, so a plain anchor stands in (and the download button reads
// the path).
mock.module("../i18n/navigation", () => ({
  usePathname: () => "/next",
  Link: ({ href, children, ...rest }: { href: string; children: React.ReactNode }) => (
    <a href={href} {...rest}>{children}</a>
  ),
}));

const { default: NightlyPage } = await import("../app/[locale]/(landing)/nightly/page");
const { default: NextNightlyPage, generateMetadata: nextMetadata } = await import(
  "../app/[locale]/(landing)/next/page"
);
const { sitemapEntries } = await import("../app/sitemap");
const { withNextEditionName } = await import("../app/lib/next-edition");

function render(page: () => React.ReactElement, locale: Locale): string {
  currentLocale = locale;
  return renderToStaticMarkup(page());
}

describe("nightly download pages", () => {
  test("/next downloads the update feed's newest cmux NEXT NIGHTLY build", () => {
    const html = render(NextNightlyPage, "en");
    // The route resolves the live feed's newest DMG, so a fresh download is
    // never the build before the one the app offers as an update.
    expect(html).toContain('href="/api/download/next"');
    expect(html).not.toContain("releases/download/nightly-next/");
    // The page never shows the NIGHTLY icon.
    expect(html).not.toContain('src="/next/icon-96.webp"');
    // The header carries the cmux logo; the tagline is the page heading.
    expect(html.match(/<h1[\s\S]*?<\/h1>/)?.[0]).toContain(enMessages.next.landing.tagline);
    // The page closes on a call to action, with no NIGHTLY blurb.
    expect(html).toContain(`>${enMessages.next.landing.ctaTitle}</h2>`);
    expect(html).not.toContain(enMessages.next.description);
    expect(html).not.toContain("cmux-nightly-macos.dmg");
  });

  test("/next demos are real cmux NEXT recordings (Chief a live mock), each with a phone encode and poster", () => {
    const html = render(NextNightlyPage, "en");
    const names = [...new Set([...html.matchAll(/src="\/next\/([\w-]+?)(?:-1032)?\.mp4"/g)].map((m) => m[1]))];
    expect(names).toEqual(["demo", "browser-use", "computer-use", "sessions"]);
    for (const name of names) {
      expect(html).toContain(`src="/next/${name}-1032.mp4" type="video/mp4" media="(max-width: 640px)"`);
      expect(html).toContain(`poster="/next/${name}-poster.webp"`);
      for (const file of [`${name}.mp4`, `${name}-1032.mp4`, `${name}-poster.webp`]) {
        expect(existsSync(new URL(`../public/next/${file}`, import.meta.url))).toBe(true);
      }
    }
    // Muted and inline; the server never autoplays or downloads a clip.
    expect(html.match(/<video[^>]*\bmuted\b[^>]*\bplaysInline\b[^>]*preload="none"/g)?.length).toBe(4);
    expect(html).not.toMatch(/<video[^>]*autoPlay/);
    // Chief is the tour's own Chief window, not a recording.
    expect(html).toContain('class="chief-mock sc-win"');
    expect(html).toContain('aria-label="Message Chief"');
    // Each demo sits beside the features it shows; Browser Use and Computer
    // Use share one section.
    for (const demo of Object.values(enMessages.next.landing.showcases)) {
      expect(html).toContain(`>${demo.title}</h3>`);
      for (const point of Object.values(demo.points)) {
        expect(html).toContain(`>${point.title.replace(/'/g, "&#x27;")}<`);
      }
    }
  });

  test("/nightly keeps downloading the classic cmux NIGHTLY DMG", () => {
    const html = render(NightlyPage, "en");
    expect(html).toContain(
      'href="https://github.com/manaflow-ai/cmux/releases/download/nightly/cmux-nightly-macos.dmg"',
    );
    expect(html).toContain('src="/logo-nightly.png"');
    expect(html).not.toContain("nightly-next");
  });

  test("/next renders translated copy in every locale", () => {
    for (const locale of locales) {
      const page = messagesByLocale[locale].next;
      expect(page).toBeDefined();
      const html = render(NextNightlyPage, locale);
      expect(html).toContain('href="/api/download/next"');
      expect(html).toContain("https://github.com/manaflow-ai/cmux/issues");
      if (locale !== "en") {
        expect(html).toContain(`>${page.landing.showcases.chief.title.replace(/'/g, "&#x27;")}</h3>`);
        expect(page.landing.showcases.chief.body).not.toBe(enMessages.next.landing.showcases.chief.body);
        expect(page.description).not.toBe(enMessages.next.description);
        expect(page.download).not.toBe(enMessages.next.download);
      }
    }
  });

  test("/next leads with the pitch, then the demos, and ends with the FAQ", () => {
    const html = render(NextNightlyPage, "en");
    const landing = enMessages.next.landing;
    const order = [
      landing.showcases.split.title,
      landing.showcases.sessions.title,
      landing.faqTitle,
    ].map((title) => html.indexOf(`>${title}<`));
    expect(order.every((index) => index > -1)).toBe(true);
    expect([...order].sort((a, b) => a - b)).toEqual(order);
    // The hero names the pitch and its subhead before the first section. The
    // English subhead is drawn with app-icon chips, so check its sentences' ends.
    for (const text of [landing.tagline, "with Chief coordinating it all.", "a CLI for programmability."]) {
      const index = html.indexOf(text);
      expect(index).toBeGreaterThan(-1);
      expect(index).toBeLessThan(order[0]);
    }
    for (const entry of Object.values(landing.faq)) {
      expect(html).toContain(entry.q.replace(/'/g, "&#x27;"));
    }
    // The FAQ and docs links stay in the cmux NEXT copy of the site.
    expect(html).toContain('href="/next/docs"');
    expect(html).toContain('href="/next/docs/layout"');
    expect(html).toContain('"@type":"FAQPage"');
  });

  test("/next leads with the live cmux NEXT window, with the hero capture for no-JS visitors", () => {
    const html = render(NextNightlyPage, "en");
    const label = withNextEditionName(enMessages.next.landing.heroAlt);
    // Interactive cmux NEXT window region with keyboard/screen-reader access.
    expect(html).toContain(`class="cmux-demo" data-ui="system" role="region" aria-label="${label}"`);
    expect(html).toContain('class="stage cm-stage"');
    // The initial interactive frame matches cmux NEXT's live split workspace.
    for (const text of [
      "Chief",
      "Fix rate limiter race",
      "eu-west staging",
      "PR #418 · rate-limit",
      "git diff",
      "Opus 5.5",
    ]) {
      expect(html).toContain(`>${text}<`);
    }
    // Without JavaScript the real capture shows instead.
    expect(html).toMatch(/<noscript>[\s\S]*hero-dark\.webp[\s\S]*<\/noscript>/);
  });

  test("/next never calls cmux lightweight", () => {
    for (const locale of ["en"] as const) {
      const text = JSON.stringify(messagesByLocale[locale].next).toLowerCase();
      for (const word of ["lightweight", "minimal", "lean "]) {
        expect(text).not.toContain(word);
      }
    }
  });

  test("/next titles itself with its own copy and stays out of search", async () => {
    const meta = await nextMetadata({ params: Promise.resolve({ locale: "ja" }) });
    expect(meta.title).toBe(messagesByLocale.ja.next.metaTitle);
    expect(meta.description).toBe(messagesByLocale.ja.next.metaDescription);
    expect(meta.openGraph.title).toBe(messagesByLocale.ja.next.metaTitle);
    expect(meta.alternates.canonical).toBe("https://cmux.com/ja/next");
    expect(meta.robots).toEqual({ index: false, follow: true });
  });

  test("/next is kept out of the sitemap until cmux NEXT ships", () => {
    expect(sitemapEntries().some((entry) => /\/next(?:\/|$)/.test(new URL(entry.url).pathname))).toBe(false);
  });
});
