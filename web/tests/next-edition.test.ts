import { describe, expect, test } from "bun:test";
import { NextRequest } from "next/server";
import middleware from "../proxy";
import { readdirSync, readFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import {
  classicEditionHref,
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
    for (const path of ["/next", "/next/", "/next/docs", "/next/docs/layout", "/next/pricing", "/ja/next", "/ja/next/docs/browser"]) {
      expect(nextEditionRoute(path, locales, "en", false)).toEqual({ kind: "pass", noindex: true });
    }
  });

  test("every other /next path serves the shared page under the /next URL", () => {
    expect(nextEditionRoute("/next/community", locales, "en", false)).toEqual({
      kind: "rewrite",
      pathname: "/en/community",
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

  test("the proxy sends /next to the root, serves NEXT at the root and classic under /classic", () => {
    const next = request("/next/docs/layout");
    expect(next.status).toBe(308);
    expect(new URL(next.headers.get("location") ?? "").pathname).toBe("/docs/layout");

    const home = request("/");
    expect(new URL(home.headers.get("x-middleware-rewrite") ?? "").pathname).toBe("/en/next");
    expect(home.headers.get("x-robots-tag")).toBeNull();

    const classic = request("/classic");
    expect(new URL(classic.headers.get("x-middleware-rewrite") ?? "").pathname).toBe("/en");
    expect(classic.headers.get("x-robots-tag")).toBeNull();

    // Classic pages other than home and docs keep their root URLs.
    const classicPricing = request("/classic/pricing");
    expect(classicPricing.status).toBe(308);
    expect(new URL(classicPricing.headers.get("location") ?? "").pathname).toBe("/pricing");
    const pricing = request("/pricing");
    expect(pricing.status).not.toBe(308);
    expect(pricing.headers.get("x-middleware-rewrite") ?? "").not.toContain("/next/");
    expect(request("/next/pricing").status).not.toBe(308);

    // A classic docs page NEXT has no page for moves to its classic copy.
    const oldDoc = request("/docs/concepts");
    expect(oldDoc.status).toBe(308);
    expect(new URL(oldDoc.headers.get("location") ?? "").pathname).toBe("/classic/docs/concepts");

    // Classic docs pass through untouched to next.config.ts's docs zone rewrite.
    expect(request("/classic/docs/concepts").headers.get("x-middleware-rewrite")).toBeNull();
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
  });

  test("cmux NEXT pricing keeps /next/pricing, since /pricing stays classic's", () => {
    expect(nextEditionRoute("/next/pricing", locales, "en", true)).toEqual({ kind: "pass", noindex: false });
    expect(nextEditionRoute("/ja/next/pricing/", locales, "en", true)).toEqual({ kind: "pass", noindex: false });
    expect(nextEditionHref("/pricing", true)).toBe("/next/pricing");
  });

  test("URLs shipped classic apps open stay classic", () => {
    for (const path of ["/pricing", "/ja/pricing", "/dashboard", "/dashboard/billing", "/billing/success", "/blog", "/community"]) {
      expect(nextEditionRoute(path, locales, "en", true)).toEqual({ kind: "pass", noindex: false });
    }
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
    expect(nextEditionRoute("/blog", locales, "en", true)).toEqual({ kind: "pass", noindex: false });
  });

  test("classic cmux lives under /classic", () => {
    const slugs = new Set(["layout", "browser"]);
    const route = (path: string) => nextEditionRoute(path, locales, "en", true, slugs);
    expect(route("/classic")).toEqual({ kind: "rewrite", pathname: "/en", locale: null, noindex: false });
    expect(route("/ja/classic/pricing")).toEqual({ kind: "redirect", pathname: "/ja/pricing" });
    expect(route("/classic/dashboard")).toEqual({ kind: "redirect", pathname: "/dashboard" });
    expect(route("/classic/docs/concepts")).toEqual({ kind: "classic-docs" });
    expect(route("/ja/classic/docs")).toEqual({ kind: "classic-docs" });
    expect(route("/docs/concepts")).toEqual({ kind: "redirect", pathname: "/classic/docs/concepts" });
    expect(route("/ja/docs/ssh/setup")).toEqual({ kind: "redirect", pathname: "/ja/classic/docs/ssh/setup" });
    expect(route("/docs/getting-started")).toEqual({ kind: "redirect", pathname: "/docs" });
    expect(route("/docs/changelog")).toEqual({ kind: "pass", noindex: false });
    expect(route("/docs/browser")).toEqual({
      kind: "rewrite",
      pathname: "/en/next/docs/browser",
      locale: null,
      noindex: false,
    });
  });

  test("classic home and docs links carry /classic; the rest keep their root URLs", () => {
    expect(classicEditionHref("/", true)).toBe("/classic");
    expect(classicEditionHref("/docs/getting-started", true)).toBe("/classic/docs/getting-started");
    expect(classicEditionHref("/docs/changelog", true)).toBe("/docs/changelog");
    expect(classicEditionHref("/pricing", true)).toBe("/pricing");
    expect(classicEditionHref("/blog", true)).toBe("/blog");
    expect(classicEditionHref("/classic/blog", true)).toBe("/classic/blog");
    expect(classicEditionHref("/pricing", false)).toBe("/pricing");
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

  test("after launch no locale's landing copy says cmux NEXT, and the nightly keeps its name", () => {
    expect(nextEditionShortName(true)).toBe("2.0");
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
      expect(withNextEditionName(next.title, true)).toBe(next.title);
    }
  });
});
