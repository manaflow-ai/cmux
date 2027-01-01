// cmux-web-test-timeout: 300
// Every Settings row carries one short sentence below its title (Mac Settings polish, 2026-12-10),
// and the catalog enforces the same budget for every language so a translation cannot wrap onto
// three lines.
import { afterAll, afterEach, expect, test } from "bun:test";
import path from "node:path";
import { readCatalog } from "../../../scripts/pages/catalog.mjs";
import { LOCALES } from "../../../scripts/pages/gen-strings.mjs";
import { resolveTestWorkerCount, runBoundedWorkers } from "../../../test/support/boundedWorkers";
import { checkLocalesRowSummaries, graphemeCount } from "../../../test/support/rowSummaryWorker";
import { schema } from "./schema";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";

const restore = installDom();
afterAll(() => restore());
const { click, renderPage, rowElement } = await import("./testing");

const LIMIT = 60;
const here = import.meta.dir;
const catalogFile = path.resolve(
  here,
  "../../../../Packages/macOS/CmuxNext/Sources/CmuxNextSettings/Localizable.xcstrings.d",
);

let page: Rendered | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
});

test("Material says what Clear Glass does in one short line, with no tooltip repeating it", async () => {
  // Appearance draws the background rows in its picker.
  page = await renderPage({ path: "/settings/appearance" });
  const line = rowElement(page.container, "appearance.backgroundBlur").querySelector<HTMLElement>(".row-help");
  expect(line?.textContent).toBe("Clear Glass shows the desktop through the wallpaper.");
  expect(line?.title).toBe("");
});

test("no description line on any Settings page is over 100 characters, in any language", async () => {
  const locales = LOCALES as string[];
  const workerCount = resolveTestWorkerCount(locales.length, {
    envVar: "CMUX_ROW_SUMMARY_WORKERS",
    maxWorkers: 6,
  });
  const perLocale = await runBoundedWorkers<string, string[]>({
    workerUrl: new URL("../../../test/support/rowSummaryWorker.ts", import.meta.url),
    items: locales,
    workerCount,
    runSerial: checkLocalesRowSummaries,
  });
  const long = new Set<string>();
  for (const entries of perLocale) {
    for (const entry of entries) long.add(entry);
  }
  expect([...long]).toEqual([]);
}, 300_000);

test("every schema summary fits 60 characters in every language", () => {
  const catalog = readCatalog(catalogFile) as {
    strings: Record<string, { localizations?: Record<string, { stringUnit?: { value?: string } }> }>;
  };
  const keys = schema.rows.flatMap((row) => (row.summary?.key ? [row.summary.key] : []));
  expect(keys.length).toBeGreaterThan(0);
  const long: string[] = [];
  for (const key of keys) {
    const localizations = catalog.strings[key]?.localizations ?? {};
    for (const locale of LOCALES as string[]) {
      const value = localizations[locale]?.stringUnit?.value;
      if (value === undefined) long.push(`${key} ${locale}: missing`);
      else if (graphemeCount(value) > LIMIT) long.push(`${key} ${locale} (${graphemeCount(value)}): ${value}`);
    }
  }
  expect(long).toEqual([]);
});

test("each switch that removes the person's own files says when, and where they go", async () => {
  page = await renderPage({ path: "/settings/general" });
  await click(page.container.querySelector<HTMLElement>('[data-phase1-action="local-storage"]')!);
  const line = (key: string) =>
    document.querySelector(`[role="dialog"] [data-row-key="${key}"] .row-help`)?.textContent ?? "";
  expect(line("worktrees.cleanOldTranscripts")).toBe("Moved to ~/.cmux/worktree-archive after 90 days unused.");
  expect(line("worktrees.cleanUnusedVMs")).toBe("Moved to ~/.cmux/worktree-archive after 30 days unused.");
});
