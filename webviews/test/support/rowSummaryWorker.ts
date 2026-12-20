// Worker/shared runner for src/pages/settings/rowSummary.test.tsx: checks every view for a slice
// of locales by reusing one mounted SettingsPage per locale instead of remounting 44 times.
import { isMainThread, parentPort, workerData } from "node:worker_threads";
import { categories } from "../../src/pages/settings/categories";
import type { ComputerUsePhase } from "../../src/pages/settings/ops";
import { installDom } from "../../src/pages/settings/testDom";
import type { IndexedEntry, IndexedResult } from "./boundedWorkers";

/** Curated Phase 1 one-sentence summaries in phase1Layout.json and BackgroundShelf intro fit 100 chars. */
export const PAGE_LIMIT = 100;

/** Characters as a reader counts them (Thai and Khmer marks join the letter they sit on). */
const segmenter = new Intl.Segmenter(undefined, { granularity: "grapheme" });
export const graphemeCount = (value: string) => [...segmenter.segment(value)].length;

const PHASES: readonly ComputerUsePhase[] = ["off", "unavailable", "starting", "ready", "version_mismatch"];
const HELPERS: ReadonlyArray<string | null> = [null, "cmux Computer Use"];

/**
 * Every description line the page draws: a row's line under its title, a card's intro, a status
 * line. `.selectable` lines show a value (a file path, a config file), not a description. A hidden
 * element is not drawn: it is a control's screen-reader description (FactsHoverCard.tsx WithFacts,
 * a device's whole fingerprint), so its text is not part of the line.
 */
export function descriptionLines(container: ParentNode): string[] {
  return [...container.querySelectorAll<HTMLElement>(".row-help:not(.selectable), [data-intro]")].map((line) => {
    if (line.childElementCount === 0) return line.textContent?.trim() ?? "";
    const drawn = line.cloneNode(true) as HTMLElement;
    for (const hidden of drawn.querySelectorAll("[hidden]")) hidden.remove();
    return drawn.textContent?.trim() ?? "";
  });
}

/**
 * Renders every Settings view for each locale in `locales` inside the caller's installed DOM,
 * returning any description lines over `PAGE_LIMIT` graphemes in deterministic order.
 */
export async function checkLocalesRowSummaries(locales: readonly string[]): Promise<string[][]> {
  const { act } = await import("react");
  const { renderPage, settle } = await import("../../src/pages/settings/testing");
  const results: string[][] = [];

  for (const locale of locales) {
    const long: string[] = [];
    const seen = new Set<string>();
    const record = (viewName: string, container: ParentNode) => {
      for (const line of descriptionLines(container)) {
        const count = graphemeCount(line);
        if (count > PAGE_LIMIT) {
          const entry = `${locale} ${viewName} (${count}): ${line}`;
          if (!seen.has(entry)) {
            seen.add(entry);
            long.push(entry);
          }
        }
      }
    };

    const page = await renderPage({
      path: `/settings/${categories[0]!.id}`,
      locale,
      mock: { values: { "appearance.experimentalControls": true } },
    });
    try {
      for (const category of categories) {
        const target = `/settings/${category.id}`;
        if (page.history.location.pathname !== target) {
          await act(async () => {
            page.history.push(target);
          });
          await settle();
        }
        record(category.id, page.container);
      }

      // Run all Computer Use states before mutating appearance.theme so the theme override cannot
      // leak into the /settings/agents views.
      await act(async () => {
        page.history.push("/settings/agents");
      });
      await settle();
      for (const phase of PHASES) {
        for (const helper of HELPERS) {
          page.provider.host = {
            ...page.provider.host,
            computer_use: {
              phase,
              accessibility: true,
              screen_recording: false,
              helper,
            },
          };
          await act(async () => {
            await page.store.refreshHost();
          });
          await settle();
          record(`computer use ${phase} ${helper ?? "unsigned"}`, page.container);
        }
      }

      let themeResult: { ok: boolean } | undefined;
      await act(async () => {
        themeResult = await page.store.set("appearance.theme", "light:GitHub Light,dark:Dracula");
        page.history.push("/settings/theme");
      });
      if (!themeResult?.ok) {
        throw new Error(`rowSummaryWorker(${locale}): failed to set appearance.theme for theme light/dark view`);
      }
      await settle();
      record("theme light/dark", page.container);
    } finally {
      page.unmount();
    }
    results.push(long);
  }
  return results;
}

if (!isMainThread && parentPort) {
  const { entries } = workerData as { entries: Array<IndexedEntry<string>> };
  const restore = installDom();
  try {
    const perLocale = await checkLocalesRowSummaries(entries.map((entry) => entry.item));
    const payload: Array<IndexedResult<string[]>> = entries.map((entry, idx) => ({
      index: entry.index,
      result: perLocale[idx]!,
    }));
    parentPort.postMessage(payload);
  } finally {
    await restore();
  }
}
