import { describe, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const WEB_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");

describe("Next.js App Router bundle splitting and zero-waterfall invariants", () => {
  test("LocaleLayout does not statically import dev-only spacing-control DevPanel and parallelizes i18n reads", () => {
    const layoutSource = readFileSync(path.join(WEB_ROOT, "app/[locale]/layout.tsx"), "utf8");
    expect(layoutSource).not.toMatch(/^import\s+.*from\s+["']\.\/components\/spacing-control["']/m);
    expect(layoutSource).toContain("process.env.NODE_ENV === \"development\"");
    expect(layoutSource).toContain("Promise.all([");
    expect(layoutSource).toContain("getMessages()");
    expect(layoutSource).toContain("getTranslations({ locale, namespace: \"meta\" })");
  });

  test("TypingTagline reads dev defaults from lightweight spacing-values without pulling DevPanel", () => {
    const typingSource = readFileSync(path.join(WEB_ROOT, "app/[locale]/typing.tsx"), "utf8");
    expect(typingSource).toContain("from \"./components/spacing-values\"");
    expect(typingSource).not.toContain("spacing-control");
  });

  test("WaitlistDialog triggers code-split via LazyWaitlistDialog with intent preload", () => {
    for (const rel of [
      "app/[locale]/components/download-button.tsx",
      "app/[locale]/components/waitlist-callout.tsx",
      "app/[locale]/components/faq-platform-answer.tsx",
    ]) {
      const source = readFileSync(path.join(WEB_ROOT, rel), "utf8");
      expect(source).not.toContain("from \"./waitlist-dialog\"");
      expect(source).toContain("LazyWaitlistDialog");
      expect(source).toContain("preloadWaitlistDialog");
      expect(source).toContain("onPointerEnter");
      expect(source).toContain("onFocus");
    }
  });

  test("DocsSearchDialog code-splits DocsSearch behind next/dynamic with intent preload", () => {
    const source = readFileSync(
      path.join(WEB_ROOT, "app/[locale]/components/docs-search-dialog.tsx"),
      "utf8",
    );
    expect(source).not.toMatch(/^import\s+(?!type\b).*from\s+["']\.\/docs-search["']/m);
    expect(source).toContain("import dynamic from \"next/dynamic\"");
    expect(source).toContain("preloadDocsSearch");
    expect(source).toContain("onPointerEnter");
    expect(source).toContain("onFocus");
  });

  test("preloadWaitlistDialog and preloadDocsSearch reuse strictly bounded O(1) singleton promises", async () => {
    const waitlist = await import("../app/[locale]/components/lazy-waitlist-dialog");
    const docsSearch = await import("../app/[locale]/components/docs-search-dialog");

    const w1 = waitlist.preloadWaitlistDialog();
    const w2 = waitlist.preloadWaitlistDialog();
    expect(w1).toBe(w2);
    expect(waitlist.hasPreloadedWaitlistDialog()).toBe(true);
    const wMod = await w1;
    expect(typeof wMod.WaitlistDialog).toBe("function");

    const d1 = docsSearch.preloadDocsSearch();
    const d2 = docsSearch.preloadDocsSearch();
    expect(d1).toBe(d2);
    expect(docsSearch.hasPreloadedDocsSearch()).toBe(true);
    const dMod = await d1;
    expect(typeof dMod.DocsSearch).toBe("function");
  });

  test("Server Components parallelize independent request/IO awaits via Promise.all", () => {
    for (const rel of [
      "app/billing/success/page.tsx",
      "app/app-pricing/page.tsx",
      "app/cloud/billing/page.tsx",
      "app/handler/[...stack]/page.tsx",
    ]) {
      const source = readFileSync(path.join(WEB_ROOT, rel), "utf8");
      expect(source).toContain("Promise.all([");
    }
  });
});
