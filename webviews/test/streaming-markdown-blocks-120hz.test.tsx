// l10n-allow-file: differential equivalence and 120Hz streaming FPS regression tests for
// open code fences, growing lists, and growing tables in IncrementalMarkdown, Markdown,
// TableBlock, and PlainCodeLines.
import { afterAll, beforeAll, describe, expect, test } from "bun:test";
import { performance } from "node:perf_hooks";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot } from "react-dom/client";
import { IncrementalMarkdown } from "../src/agent-session/acpmux/conversation/incrementalMarkdown";
import { Markdown } from "../src/agent-session/acpmux/conversation/Markdown";
import { teardownDom } from "./support/domTeardown";

const dom = new JSDOM("<!doctype html>", { url: "http://localhost/" });
const scope = globalThis as Record<string, unknown>;
const saved = (
  [
    "IS_REACT_ACT_ENVIRONMENT",
    "window",
    "document",
    "navigator",
    "HTMLElement",
    "Node",
    "Element",
    "DocumentFragment",
    "SVGElement",
    "getComputedStyle",
    "CSS",
  ] as const
).map((key) => [key, key in scope, scope[key]] as const);

beforeAll(() => {
  scope.IS_REACT_ACT_ENVIRONMENT = true;
  scope.window = dom.window;
  scope.document = dom.window.document;
  scope.navigator = dom.window.navigator;
  scope.HTMLElement = dom.window.HTMLElement;
  scope.Node = dom.window.Node;
  scope.Element = dom.window.Element;
  scope.DocumentFragment = dom.window.DocumentFragment;
  scope.SVGElement = dom.window.SVGElement;
  scope.getComputedStyle = dom.window.getComputedStyle.bind(dom.window);
  scope.CSS = { escape: (s: string) => s };
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window });
});

function normalizeIds(html: string): string {
  return html.replace(/id="[^"]*"/g, 'id="X"');
}

describe("120Hz streaming markdown blocks (open code fences, lists, tables)", () => {
  test("IncrementalMarkdown updates open code fences in O(delta) and matches fresh parse across partial and full closers", () => {
    const parser = new IncrementalMarkdown();
    const chunks = ["Here is the implementation:\n\n```typescript\n"];
    for (let i = 0; i < 300; i += 1) {
      chunks.push(`  const value_${i} = computeMetric(${i}, "stream_key_${i}");\n`);
    }
    // Partial backticks, blank indent, then real closer + follow-up prose.
    chunks.push("  ");
    chunks.push("`");
    chunks.push("``");
    chunks.push("\n\nDone.");

    let text = "";
    let totalParsedChars = 0;
    const parseMs: number[] = [];
    for (const chunk of chunks) {
      text += chunk;
      const t0 = performance.now();
      parser.advance(text, { streaming: true });
      parseMs.push(performance.now() - t0);
      totalParsedChars += parser.lastParsedLength;

      const fresh = new IncrementalMarkdown();
      fresh.advance(text, { streaming: true });
      const got = [...parser.closedBlocks, ...parser.tailBlocks].map((b) => b.block);
      const want = [...fresh.closedBlocks, ...fresh.tailBlocks].map((b) => b.block);
      expect(got).toEqual(want);
    }

    // O(L) total parsed chars (~2x final length: once streaming + once on close), never O(L^2) (~3M chars).
    expect(totalParsedChars).toBeLessThan(text.length * 3);
    const p50 = +[...parseMs].sort((a, b) => a - b)[Math.floor(parseMs.length / 2)]!.toFixed(4);
    console.info(
      `[bench:stream-open-fence] 300 lines finalLen=${text.length} totalParsedChars=${totalParsedChars} p50=${p50}ms`,
    );
  });

  test("IncrementalMarkdown preserves unchanged list item and table row object references while streaming", () => {
    const listParser = new IncrementalMarkdown();
    let listText = "Findings:\n\n";
    let prevItems: readonly unknown[] = [];
    let reusedListItems = 0;
    for (let i = 0; i < 40; i += 1) {
      listText += `- **Item ${i}**: Verified \`mod_${i}.ts\`\n`;
      listParser.advance(listText, { streaming: true });
      const block = listParser.tailBlocks.at(-1)?.block;
      expect(block?.type).toBe("list");
      if (block?.type === "list") {
        for (let k = 0; k < Math.min(prevItems.length, block.items.length); k += 1) {
          if (block.items[k] === prevItems[k]) reusedListItems += 1;
        }
        prevItems = block.items;
      }
    }
    // Every prior item across 40 streamed items (sum 0..39 = 780) retains identical object identity.
    expect(reusedListItems).toBe(780);

    const tableParser = new IncrementalMarkdown();
    let tableText = "Metrics:\n\n| Metric | Before | After |\n| --- | ---: | ---: |\n";
    let prevRows: readonly unknown[] = [];
    let prevHeader: unknown;
    let prevAlign: unknown;
    let reusedTableRows = 0;
    let headerReused = 0;
    for (let i = 0; i < 50; i += 1) {
      tableText += `| m_${i} | ${i}.0 ms | 0.1 ms |\n`;
      tableParser.advance(tableText, { streaming: true });
      const block = tableParser.tailBlocks.at(-1)?.block;
      expect(block?.type).toBe("table");
      if (block?.type === "table") {
        if (block.header === prevHeader && block.align === prevAlign) headerReused += 1;
        for (let k = 0; k < Math.min(prevRows.length, block.rows.length); k += 1) {
          if (block.rows[k] === prevRows[k]) reusedTableRows += 1;
        }
        prevRows = block.rows;
        prevHeader = block.header;
        prevAlign = block.align;
      }
    }
    expect(headerReused).toBeGreaterThanOrEqual(45);
    expect(reusedTableRows).toBeGreaterThan(1100);
  });

  test("Markdown streaming renders produce byte-for-byte identical DOM for 128-line code blocks, 50-item lists, and 40-row tables", () => {
    const verifyStream = (name: string, chunks: string[], expectedSelector: string, expectedCount: number) => {
      const container = document.createElement("div");
      document.body.appendChild(container);
      const root = createRoot(container);
      let text = "";
      const times: number[] = [];
      for (const ch of chunks) {
        text += ch;
        const t0 = performance.now();
        act(() => {
          root.render(
            <Markdown streaming plainCode>
              {text}
            </Markdown>,
          );
        });
        times.push(performance.now() - t0);
      }
      act(() => {
        root.render(
          <Markdown streaming={false} plainCode>
            {text}
          </Markdown>,
        );
      });
      const streamedHtml = container.innerHTML;
      const count = container.querySelectorAll(expectedSelector).length;
      act(() => root.unmount());
      container.remove();

      const refContainer = document.createElement("div");
      document.body.appendChild(refContainer);
      const refRoot = createRoot(refContainer);
      act(() => {
        refRoot.render(
          <Markdown streaming={false} plainCode>
            {text}
          </Markdown>,
        );
      });
      const refHtml = refContainer.innerHTML;
      act(() => refRoot.unmount());
      refContainer.remove();

      expect(count).toBe(expectedCount);
      expect(normalizeIds(streamedHtml)).toBe(normalizeIds(refHtml));
      const sorted = [...times].sort((a, b) => a - b);
      const p50 = +sorted[Math.floor(sorted.length * 0.5)]!.toFixed(3);
      const p95 = +sorted[Math.floor(sorted.length * 0.95)]!.toFixed(3);
      console.info(`[bench:stream-md] ${name}: tokens=${chunks.length} p50=${p50}ms p95=${p95}ms`);
    };

    const codeChunks = ["Implementation:\n\n```typescript\n"];
    for (let i = 0; i < 128; i += 1) codeChunks.push(`  const value_${i} = computeMetric(${i});\n`);
    verifyStream("128-line open code fence", codeChunks, "pre.cv-code-plain > div.cv-code-plain__line", 128);

    const listChunks = ["Findings:\n\n"];
    for (let i = 0; i < 50; i += 1) {
      listChunks.push(
        `- **Item ${i}**: Checked \`src/module_${i}.ts\` and verified \`compute()\` passes with [PR #${i}](https://example.com/${i}).\n`,
      );
    }
    verifyStream("50-item streaming list", listChunks, "ul.cv-ul > li", 50);

    const tableChunks = ["Metrics:\n\n| Metric | Before | After | Delta |\n| --- | ---: | ---: | ---: |\n"];
    for (let i = 0; i < 40; i += 1) {
      tableChunks.push(`| metric_${i} | ${(i * 1.3).toFixed(2)} ms | ${(i * 0.1).toFixed(2)} ms | -92% |\n`);
    }
    verifyStream("40-row streaming table", tableChunks, "tbody > tr", 40);
  }, 30_000);
});
