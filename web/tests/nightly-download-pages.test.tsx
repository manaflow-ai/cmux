import { describe, expect, mock, test } from "bun:test";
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

describe("nightly and NEXT landing pages", () => {
  test("the NEXT homepage links Download to the NEXT edition's download confirmation", () => {
    const html = render(NextNightlyPage, "en");
    const downloads = [...html.matchAll(/<a href="([^"]+)"[^>]* aria-label="Download for Mac"/g)];
    // The confirmation page starts the NEXT DMG for the visitor's Mac (31a9d927: direct DMG downloads).
    expect(downloads.map((match) => match[1])).toEqual([
      "/download/confirmation?dl=1&amp;edition=next",
      "/download/confirmation?dl=1&amp;edition=next",
    ]);
    expect(html).not.toContain("releases/download/nightly-next/");
    // The page never shows the NIGHTLY icon.
    expect(html).not.toContain('src="/next/icon-96.webp"');
    // The hero carries the cmux logo, as on the home page; the tagline is the page heading.
    expect(html).toContain('alt="cmux icon"');
    expect(html.match(/<h1[\s\S]*?<\/h1>/)?.[0]).toContain(enMessages.next.landing.tagline);
    // The page closes on the home page's Download and GitHub buttons, with no NIGHTLY blurb.
    expect(html).toContain('id="download"');
    expect(html).not.toContain(enMessages.next.description);
    expect(html).not.toContain("cmux-nightly-macos.dmg");
  });

  test("/next is the tour, then the FAQ and the home page's Community list", () => {
    const html = render(NextNightlyPage, "en");
    expect(html).not.toContain("<video");
    expect(html).not.toContain('class="next-card');
    const faqAt = html.indexOf('id="faq"');
    const communityAt = html.indexOf('data-dev="community"');
    expect(faqAt).toBeGreaterThan(-1);
    expect(communityAt).toBeGreaterThan(faqAt);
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
      expect(html).toContain('href="/download/confirmation?dl=1&amp;edition=next"');
      expect(html).toContain("https://github.com/manaflow-ai/cmux/issues");
      if (locale !== "en") {
        expect(html).toContain(`>${page.landing.faqTitle}<`);
        expect(page.description).not.toBe(enMessages.next.description);
        expect(page.download).not.toBe(enMessages.next.download);
      }
    }
  });

  test("/next leads with the pitch, then the FAQ", () => {
    const html = render(NextNightlyPage, "en");
    const landing = enMessages.next.landing;
    const order = [
      landing.faqTitle,
    ].map((title) => html.indexOf(`>${title}<`));
    expect(order.every((index) => index > -1)).toBe(true);
    expect([...order].sort((a, b) => a - b)).toEqual(order);
    // The hero names the pitch and its subhead before the first section. The
    // English subhead is drawn with app-icon chips, so check its sentences' ends.
    for (const text of [landing.tagline, "with Chief coordinating it all.", "for programmability."]) {
      const index = html.indexOf(text);
      expect(index).toBeGreaterThan(-1);
      expect(index).toBeLessThan(order[0]);
    }
    for (const entry of Object.values(landing.faq)) {
      expect(html).toContain(entry.q.replace(/'/g, "&#x27;"));
    }
    // The FAQ and docs links stay in the cmux NEXT copy of the site.
    // /docs stays classic cmux's after launch, so cmux NEXT's docs keep /next/docs.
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
      "zsh",
      "cmux welcome",
      "GPT-6.3 Astra",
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

  test("the NEXT home titles itself with its own copy and is the root page", async () => {
    const meta = await nextMetadata({ params: Promise.resolve({ locale: "ja" }) });
    expect(meta.title).toBe(messagesByLocale.ja.next.metaTitle);
    expect(meta.description).toBe(messagesByLocale.ja.next.metaDescription);
    expect(meta.openGraph.title).toBe(messagesByLocale.ja.next.metaTitle);
    expect(meta.openGraph.images).toEqual([
      {
        url: "https://cmux.com/next/og.png",
        width: 2400,
        height: 1260,
        type: "image/png",
        alt: messagesByLocale.ja.next.metaTitle,
      },
    ]);
    expect(meta.twitter.images).toEqual([
      {
        url: "https://cmux.com/next/og.png",
        alt: messagesByLocale.ja.next.metaTitle,
      },
    ]);
    expect(meta.alternates.canonical).toBe("https://cmux.com/ja/");
    expect(meta.robots).toBeUndefined();
  });

  test("/next is kept out of the sitemap until cmux NEXT ships", () => {
    expect(sitemapEntries().some((entry) => /\/next(?:\/|$)/.test(new URL(entry.url).pathname))).toBe(false);
  });
});
