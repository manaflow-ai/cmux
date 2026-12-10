import { describe, expect, test } from "bun:test";
import { existsSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { NextRequest } from "next/server";
import { unstable_getResponseFromNextConfig } from "next/experimental/testing/server";
import nextConfig from "../next.config";
import middleware from "../proxy";
import {
  docsLinkFallback,
  fixedDocsLinkFallbackPaths,
} from "../app/lib/docs-link-fallbacks";

const webRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const docsRoot = path.join(webRoot, "app/[locale]/(landing)/docs");

function request(pathname: string) {
  return middleware(new NextRequest(`https://cmux.com${pathname}`, {
    headers: { host: "cmux.com" },
  }));
}

describe("published docs links after the NEXT cutover", () => {
  test.each([
    ["/docs/mobile", "/classic/docs/ios"],
    ["/docs/mobile/?ref=whats-new", "/classic/docs/ios?ref=whats-new"],
    ["/ja/docs/mobile", "/ja/classic/docs/ios"],
  ])("cmux.com%s redirects to %s", (from, to) => {
    const response = request(from);
    expect(response.status).toBe(307);
    expect(response.headers.get("location")).toBe(`https://cmux.com${to}`);
  });

  test.each([
    ["/docs/agents", "/en/next/docs/agents"],
    ["/docs/cli", "/en/next/docs/cli"],
  ])("%s serves the NEXT page at %s", (from, to) => {
    const response = request(from);
    expect(response.status).toBe(200);
    expect(response.headers.get("location")).toBeNull();
    expect(new URL(response.headers.get("x-middleware-rewrite") ?? "").pathname).toBe(to);
  });

  test.each([
    ["/docs/next", "/docs/nightly/next"],
    ["/en/docs/next/agents", "/docs/nightly/next/agents"],
    ["/docs/next/cli", "/docs/nightly/next/cli"],
    ["/docs/next/settings", "/docs/nightly/next/settings"],
  ])("%s keeps its nightly redirect to %s", async (from, to) => {
    const response = await unstable_getResponseFromNextConfig({
      url: `https://cmux.com${from}`,
      nextConfig,
    });
    expect(response.status).toBe(307);
    expect(response.headers.get("location")).toBe(`https://cmux.com${to}`);
  });
});

describe("classic fallback targets", () => {
  test("every target is a docs page", () => {
    const sources = [...fixedDocsLinkFallbackPaths, "/docs/next", "/docs/next/cli", "/docs/next/remote"];
    for (const source of sources) {
      const target = docsLinkFallback(source);
      expect(target).toBeDefined();
      const page = path.join(docsRoot, (target ?? "").replace(/^\/docs\//u, ""), "page.tsx");
      expect(existsSync(page)).toBe(true);
    }
  });

  // A fallback must never shadow a real page: remove it when the page is added.
  test("no fixed fallback path has a classic docs page", () => {
    for (const source of fixedDocsLinkFallbackPaths) {
      const dir = path.join(docsRoot, source.replace(/^\/docs\//u, ""));
      expect(existsSync(dir)).toBe(false);
    }
  });
});
