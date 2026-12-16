import { describe, expect, test } from "bun:test";
import { NextRequest } from "next/server";
import middleware from "../proxy";
import { siteHrefs } from "../app/[locale]/components/site-hrefs";
import { readdirSync, readFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import {
  editionLinkHref,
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

test("the iOS header and footer use NEXT navigation without moving the iOS page", () => {
  const next = siteHrefs("next", "/", true);
  for (const path of ["/ios", "/ios/"]) {
    expect(siteHrefs(undefined, path, true)).toEqual(next);
  }
  expect(siteHrefs(undefined, "/docs/ios", true).edition).toBe("classic");
  expect(nextEditionRoute("/ja/ios", locales, "en", true)).toEqual({ kind: "pass", noindex: false });
});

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

  test("the proxy serves NEXT's home at /, classic's at /classic, and leaves classic URLs alone", () => {
    const home = request("/");
    expect(new URL(home.headers.get("x-middleware-rewrite") ?? "").pathname).toBe("/en/next");
    expect(home.headers.get("x-robots-tag")).toBeNull();

    const classic = request("/classic");
    expect(new URL(classic.headers.get("x-middleware-rewrite") ?? "").pathname).toBe("/en");
    expect(classic.headers.get("x-robots-tag")).toBeNull();

    // cmux NEXT's docs and pricing keep /next; other /next URLs go to the root page.
    expect(request("/next/docs/layout").status).not.toBe(308);
    expect(request("/next/pricing").status).not.toBe(308);
    const nextHome = request("/next");
    expect(nextHome.status).toBe(308);
    expect(new URL(nextHome.headers.get("location") ?? "").pathname).toBe("/");

    // Classic pages never moved: /classic/<page> is <page>.
    for (const [from, to] of [["/classic/pricing", "/pricing"], ["/classic/docs/concepts", "/docs/concepts"]]) {
      const moved = request(from);
      expect(moved.status).toBe(308);
      expect(new URL(moved.headers.get("location") ?? "").pathname).toBe(to);
    }

    // Classic docs, pricing, sign-in and the dashboard keep their URLs.
    for (const path of ["/docs/concepts", "/docs/keyboard-shortcuts", "/pricing", "/handler/sign-in", "/dashboard"]) {
      const response = request(path);
      expect(response.status).not.toBe(308);
      expect(response.headers.get("x-middleware-rewrite") ?? "").not.toContain("/next");
    }

    // A docs page only cmux NEXT has (shipped NEXT builds link /docs/server) goes to /next/docs.
    const nextOnlyDoc = request("/docs/server");
    expect(nextOnlyDoc.status).toBe(307);
    expect(new URL(nextOnlyDoc.headers.get("location") ?? "").pathname).toBe("/next/docs/server");
    expect(request("/next/hero-dark.webp").headers.get("x-robots-tag")).toBeNull();
  });
});

describe("cmux NEXT copy of the site, after launch", () => {
  const nextOnly = new Set(["server", "layout"]);
  const route = (path: string) => nextEditionRoute(path, locales, "en", true, nextOnly);

  test("only the home page changes hands", () => {
    expect(route("/")).toEqual({ kind: "rewrite", pathname: "/en/next", locale: null, noindex: false });
    expect(route("/ja")).toEqual({ kind: "rewrite", pathname: "/ja/next", locale: "ja", noindex: false });
    expect(route("/classic")).toEqual({ kind: "rewrite", pathname: "/en", locale: null, noindex: false });
    expect(route("/ja/classic/")).toEqual({ kind: "rewrite", pathname: "/ja", locale: "ja", noindex: false });
  });

  test("URLs shipped classic apps open stay classic", () => {
    for (const path of [
      "/docs", "/docs/getting-started", "/docs/keyboard-shortcuts", "/docs/notifications", "/docs/cloud/machines",
      "/ja/docs/configuration", "/docs/changelog", "/pricing", "/ja/pricing", "/dashboard", "/dashboard/billing",
      "/handler/sign-in", "/authorize", "/auth/callback", "/api/billing/portal", "/app-pricing", "/blog", "/community",
    ]) {
      expect(route(path)).toEqual({ kind: "pass", noindex: false });
    }
  });

  test("cmux NEXT's docs and pricing keep /next; other /next URLs go to the root page", () => {
    for (const path of ["/next/docs", "/next/docs/layout", "/ja/next/docs/browser", "/next/pricing", "/next/pricing/"]) {
      expect(route(path)).toEqual({ kind: "pass", noindex: false });
    }
    expect(route("/next")).toEqual({ kind: "redirect", pathname: "/" });
    expect(route("/ja/next/")).toEqual({ kind: "redirect", pathname: "/ja" });
    expect(route("/next/dashboard")).toEqual({ kind: "redirect", pathname: "/dashboard" });
    expect(route("/next/download")).toEqual({ kind: "redirect", pathname: "/download" });
  });

  test("shared pages answer under /next with cmux NEXT's links", () => {
    expect(route("/next/community")).toEqual({ kind: "rewrite", pathname: "/en/community", locale: null, noindex: true });
    expect(route("/next/download/confirmation")).toEqual({
      kind: "rewrite", pathname: "/en/download/confirmation", locale: null, noindex: true,
    });
    expect(route("/ja/next/blog/zen-of-cmux/")).toEqual({
      kind: "rewrite", pathname: "/ja/blog/zen-of-cmux", locale: "ja", noindex: true,
    });
  });

  test("links on a /next page stay on cmux NEXT", () => {
    expect(editionLinkHref("/next/blog", "/blog/zen-of-cmux", true)).toBe("/next/blog/zen-of-cmux");
    expect(editionLinkHref("/next/blog", "/community?x=1", true)).toBe("/next/community?x=1");
    expect(editionLinkHref("/next/blog", "/next/docs", true)).toBe("/next/docs");
    expect(editionLinkHref("/next/blog", "/dashboard", true)).toBe("/dashboard");
    expect(editionLinkHref("/next/blog", "/docs/changelog", true)).toBe("/docs/changelog");
    expect(editionLinkHref("/blog", "/blog/zen-of-cmux", true)).toBe("/blog/zen-of-cmux");
    expect(editionLinkHref("/next/blog", "/blog/zen-of-cmux", false)).toBe("/blog/zen-of-cmux");
  });

  test("/classic/<page> redirects to the classic page's unchanged URL", () => {
    expect(route("/classic/pricing")).toEqual({ kind: "redirect", pathname: "/pricing" });
    expect(route("/ja/classic/docs/api")).toEqual({ kind: "redirect", pathname: "/ja/docs/api" });
    expect(route("/classic/dashboard")).toEqual({ kind: "redirect", pathname: "/dashboard" });
  });

  test("a docs page only cmux NEXT has goes to /next/docs", () => {
    expect(route("/docs/server")).toEqual({ kind: "redirect", pathname: "/next/docs/server", status: 307 });
    expect(route("/ja/docs/layout/")).toEqual({ kind: "redirect", pathname: "/ja/next/docs/layout", status: 307 });
  });

  test("links", () => {
    expect(nextEditionHref("/", true)).toBe("/");
    expect(nextEditionHref("/docs/layout", true)).toBe("/next/docs/layout");
    expect(nextEditionHref("/pricing", true)).toBe("/next/pricing");
    expect(classicEditionHref("/", true)).toBe("/classic");
    expect(classicEditionHref("/docs/getting-started", true)).toBe("/docs/getting-started");
    expect(classicEditionHref("/pricing", true)).toBe("/pricing");
    expect(classicEditionHref("/pricing", false)).toBe("/pricing");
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
