import { describe, expect, test } from "bun:test";
import { NextRequest } from "next/server";
import middleware from "../proxy";
import { readdirSync, readFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import {
  nextEditionHref,
  nextEditionRoute,
  nextEditionShortName,
  withNextEditionName,
} from "../app/lib/next-edition";

const locales = ["en", "ja", "pt-BR"];

function request(path: string) {
  return middleware(new NextRequest(`https://cmux.com${path}`, { headers: { host: "cmux.com" } }));
}

describe("cmux NEXT copy of the site, before launch", () => {
  test("cmux NEXT's own pages serve under /next, kept out of search", () => {
    for (const path of ["/next", "/next/", "/next/docs", "/next/docs/layout", "/ja/next", "/ja/next/docs/browser"]) {
      expect(nextEditionRoute(path, locales, "en", false)).toEqual({ kind: "pass", noindex: true });
    }
  });

  test("every other /next path serves the shared page under the /next URL", () => {
    expect(nextEditionRoute("/next/pricing", locales, "en", false)).toEqual({
      kind: "rewrite",
      pathname: "/en/pricing",
      locale: null,
      noindex: true,
    });
    expect(nextEditionRoute("/pt-BR/next/blog/zen-of-cmux/", locales, "en", false)).toEqual({
      kind: "rewrite",
      pathname: "/pt-BR/blog/zen-of-cmux",
      locale: "pt-BR",
      noindex: true,
    });
  });

  test("the main site and files are untouched", () => {
    for (const path of ["/", "/docs", "/pricing", "/ja", "/nextjs", "/next/hero-dark.webp", "/next/icon-96.webp"]) {
      expect(nextEditionRoute(path, locales, "en", false)).toEqual({ kind: "pass", noindex: false });
    }
  });

  test("links point under /next", () => {
    expect(nextEditionHref("/", false)).toBe("/next");
    expect(nextEditionHref("/docs/layout", false)).toBe("/next/docs/layout");
  });

  test("the proxy marks /next responses noindex and serves shared pages there", () => {
    const shared = request("/next/pricing");
    expect(shared.headers.get("x-robots-tag")).toBe("noindex");
    expect(new URL(shared.headers.get("x-middleware-rewrite") ?? "").pathname).toBe("/en/pricing");

    expect(request("/next").headers.get("x-robots-tag")).toBe("noindex");
    expect(request("/next/docs/layout").headers.get("x-robots-tag")).toBe("noindex");
    expect(request("/pricing").headers.get("x-robots-tag")).toBeNull();
    expect(request("/next/hero-dark.webp").headers.get("x-robots-tag")).toBeNull();
  });
});

describe("cmux NEXT copy of the site, after launch", () => {
  test("/next URLs redirect to the same page without /next", () => {
    expect(nextEditionRoute("/next", locales, "en", true)).toEqual({ kind: "redirect", pathname: "/" });
    expect(nextEditionRoute("/ja/next/", locales, "en", true)).toEqual({ kind: "redirect", pathname: "/ja" });
    expect(nextEditionRoute("/next/docs/layout", locales, "en", true)).toEqual({
      kind: "redirect",
      pathname: "/docs/layout",
    });
    expect(nextEditionRoute("/next/pricing", locales, "en", true)).toEqual({ kind: "redirect", pathname: "/pricing" });
  });

  test("the root serves cmux NEXT's own pages", () => {
    expect(nextEditionRoute("/", locales, "en", true)).toEqual({
      kind: "rewrite",
      pathname: "/en/next",
      locale: null,
      noindex: false,
    });
    expect(nextEditionRoute("/ja/docs/layout", locales, "en", true)).toEqual({
      kind: "rewrite",
      pathname: "/ja/next/docs/layout",
      locale: "ja",
      noindex: false,
    });
    expect(nextEditionRoute("/pricing", locales, "en", true)).toEqual({ kind: "pass", noindex: false });
  });

  test("links drop the prefix", () => {
    expect(nextEditionHref("/", true)).toBe("/");
    expect(nextEditionHref("/docs/layout", true)).toBe("/docs/layout");
  });
});

describe("the product name follows the launch flag", () => {
  const messagesDir = resolve(dirname(fileURLToPath(import.meta.url)), "../messages");
  const nextMessages = readdirSync(messagesDir)
    .filter((file) => file.endsWith(".json"))
    .map((file) => ({
      locale: file.replace(/\.json$/u, ""),
      next: JSON.parse(readFileSync(resolve(messagesDir, file), "utf8")).next,
    }));

  test("before launch the site says cmux NEXT, as written", () => {
    expect(nextEditionShortName(false)).toBe("NEXT");
    for (const { next } of nextMessages) {
      expect(withNextEditionName(next.metaTitle, false)).toBe(next.metaTitle);
      expect(withNextEditionName(next.landing.faq.whatIs.q, false)).toBe(next.landing.faq.whatIs.q);
    }
  });

  test("after launch every locale's landing copy says cmux 1.0, and the nightly keeps its name", () => {
    expect(nextEditionShortName(true)).toBe("1.0");
    expect(nextMessages.length).toBeGreaterThan(1);
    for (const { locale, next } of nextMessages) {
      const shown = [
        next.metaTitle,
        next.metaDescription,
        next.landing.heroAlt,
        next.landing.showcases.split.label,
        next.landing.showcases.chief.label,
        next.landing.showcases.use.browserLabel,
        next.landing.showcases.use.computerLabel,
        next.landing.showcases.sessions.label,
        ...Object.values(next.landing.faq as Record<string, { q: string }>).map((item) => item.q),
      ].map((text: string) => withNextEditionName(text, true));
      for (const text of shown) {
        expect({ locale, text, stale: /cmux NEXT(?! NIGHTLY)/u.test(text) }).toEqual({ locale, text, stale: false });
      }
      expect(withNextEditionName(next.metaTitle, true)).toContain("cmux 1.0");
      expect(withNextEditionName(next.landing.faq.whatIs.q, true)).toContain("cmux 1.0");
      expect(withNextEditionName(next.title, true)).toBe(next.title);
    }
  });
});
