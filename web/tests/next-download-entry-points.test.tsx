import { describe, expect, mock, test } from "bun:test";
import { cloneElement, isValidElement, type ReactElement, type ReactNode } from "react";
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

function translator(namespace?: string) {
  const t = createTranslator({
    locale: currentLocale,
    messages: messagesByLocale[currentLocale],
    namespace: namespace as never,
  });
  return t;
}

mock.module("next-intl", () => ({
  useTranslations: (namespace?: string) => translator(namespace),
  useLocale: () => currentLocale,
}));

const PlainLink = ({ href, children, ...rest }: { href: string; children?: ReactNode }) => (
  <a href={href} {...rest}>
    {children}
  </a>
);

mock.module("../i18n/navigation", () => ({
  Link: PlainLink,
  usePathname: () => "/",
  useRouter: () => ({ push: () => undefined }),
}));

// The Download menu's popup mounts only while open. These stand-ins render
// every part in place so the menu's full item list renders statically.
const Pass = ({ children }: { children?: ReactNode }) => <>{children}</>;
mock.module("@base-ui-components/react/menu", () => ({
  Menu: {
    Root: Pass,
    Trigger: ({ children }: { children?: ReactNode }) => <button type="button">{children}</button>,
    Portal: Pass,
    Positioner: Pass,
    Popup: ({ children }: { children?: ReactNode }) => <div role="menu">{children}</div>,
    Item: ({ render, children }: { render?: ReactElement; children?: ReactNode }) =>
      render && isValidElement(render) ? (
        cloneElement(render as ReactElement<{ children?: ReactNode; role?: string }>, { role: "menuitem" }, children)
      ) : (
        <div role="menuitem">{children}</div>
      ),
    Separator: () => <hr />,
    Group: Pass,
    GroupLabel: Pass,
  },
}));

mock.module("../app/[locale]/components/waitlist-dialog", () => ({
  WaitlistDialog: () => null,
}));

const { DownloadButton } = await import("../app/[locale]/components/download-button");
const { MacBuildLinks } = await import("../app/[locale]/components/mac-build-links");
const { NextCallout } = await import("../app/[locale]/components/next-callout");

function render(node: ReactElement, locale: Locale = "en"): string {
  currentLocale = locale;
  return renderToStaticMarkup(node);
}

function menuItems(html: string): string[] {
  return [...html.matchAll(/<a[^>]*role="menuitem"[^>]*>/g)].map((m) => m[0]);
}

describe("cmux NEXT entry points on cmux.com", () => {
  test("the Download menu offers all three macOS builds followed by cmux NEXT", () => {
    const html = render(<DownloadButton location="hero" />);
    const items = menuItems(html);
    const hrefs = items.map((tag) => tag.match(/href="([^"]*)"/)?.[1]);
    expect(hrefs.slice(0, 3)).toEqual([
      "/download/confirmation?dl=1",
      "/download/confirmation?dl=1&amp;arch=x86_64",
      "/download/confirmation?dl=1&amp;arch=universal",
    ]);
    expect(hrefs).toContain("/next");
    expect(hrefs.indexOf("/next")).toBe(3);
    expect(html).toContain("Apple Silicon");
    expect(html).toContain("Intel");
    expect(html).toContain("Universal");
    expect(html).toContain("cmux NEXT");
  });

  test("both edition download buttons start direct downloads via confirmation (never GitHub) and only Classic offers iOS and Browser Nightly", () => {
    const nextHtml = render(<DownloadButton edition="next" />);
    const classicHtml = render(<DownloadButton edition="classic" />);
    const nextItems = menuItems(nextHtml);
    const classicItems = menuItems(classicHtml);
    expect(nextHtml).not.toContain("github.com/manaflow-ai/cmux/releases");
    expect(classicHtml).not.toContain("github.com/manaflow-ai/cmux/releases");
    expect(nextItems.slice(0, 3).map((tag) => tag.match(/href="([^"]*)"/)?.[1])).toEqual([
      "/download/confirmation?dl=1&amp;edition=next",
      "/download/confirmation?dl=1&amp;arch=x86_64&amp;edition=next",
      "/download/confirmation?dl=1&amp;arch=universal&amp;edition=next",
    ]);
    expect(classicItems.slice(0, 3).map((tag) => tag.match(/href="([^"]*)"/)?.[1])).toEqual([
      "/download/confirmation?dl=1",
      "/download/confirmation?dl=1&amp;arch=x86_64",
      "/download/confirmation?dl=1&amp;arch=universal",
    ]);
    for (const href of ["/ios", "/browser"]) {
      expect(nextItems.some((item) => item.includes(`href="${href}"`))).toBe(false);
      expect(classicItems.some((item) => item.includes(`href="${href}"`))).toBe(true);
    }
  });

  test("MacBuildLinks defaults to Apple Silicon and links directly to Intel and Universal for both editions", () => {
    const nextHtml = render(<MacBuildLinks edition="next" location="next-hero" />);
    expect(nextHtml).toContain("Apple Silicon");
    expect(nextHtml).toContain("Other builds:");
    expect(nextHtml).toContain('href="/download/confirmation?dl=1&amp;arch=x86_64&amp;edition=next"');
    expect(nextHtml).toContain('href="/download/confirmation?dl=1&amp;arch=universal&amp;edition=next"');

    const classicHtml = render(<MacBuildLinks edition="classic" location="hero" />);
    expect(classicHtml).toContain("Apple Silicon");
    expect(classicHtml).toContain('href="/download/confirmation?dl=1&amp;arch=x86_64"');
    expect(classicHtml).toContain('href="/download/confirmation?dl=1&amp;arch=universal"');
  });

  test("MacBuildLinks can drop the active build and keep trailing links on its one line", () => {
    const html = render(
      <MacBuildLinks edition="next" location="next-hero" showActiveBuild={false}>
        {" · "}
        <a href="/docs">Read the docs</a>
      </MacBuildLinks>,
    );
    expect(html.match(/<p\b/g)).toHaveLength(1);
    const text = html.replace(/<[^>]+>/g, "").replace(/&amp;/g, "&");
    expect(text).toBe("Other builds: Intel · Universal · Read the docs");
  });

  test("the classic home page hero uses the original cmux NEXT invitation and links to the site root", () => {
    const html = render(<NextCallout />);
    expect(html).toContain('href="/"');
    expect(html).toContain(">New: try ");
    expect(html).toContain(">cmux NEXT</a>, the next generation of cmux.");
  });

  test("the hero line and menu entry are translated in every locale", () => {
    for (const locale of locales) {
      const callout = messagesByLocale[locale].home.nextCallout;
      expect(callout).toBeString();
      expect(callout).toContain("<link>cmux NEXT</link>");
      if (locale !== "en") {
        expect(callout).not.toBe(enMessages.home.nextCallout);
      }
      const html = render(<NextCallout />, locale);
      expect(html).toContain(locale === "en" ? 'href="/"' : `href="/${locale}"`);
      const menu = render(<DownloadButton location="hero" />, locale);
      expect(menu).toContain(messagesByLocale[locale].next.title);
    }
  });
});
