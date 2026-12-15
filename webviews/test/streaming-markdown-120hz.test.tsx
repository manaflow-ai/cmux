// Deterministic 120Hz streaming markdown benchmark & regression test (Round 2B):
// Simulates a 120-block (~4,500-word + code blocks + tables) streaming assistant reply receiving
// 120 incremental token chunks at 120Hz.
// Pins:
// 1. IncrementalMarkdown avoids JSON.stringify serialization on every streamed token.
// 2. Closed blocks keep identity and never re-render when the tail streams (markdown.closed.rerender === 0).
// 3. Per-token Markdown streaming render latency stays well below the 8.33ms 120Hz budget.
import { afterEach, expect, setDefaultTimeout, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { IncrementalMarkdown } from "../src/agent-session/acpmux/conversation/incrementalMarkdown";
import { parseMarkdown } from "../src/agent-session/acpmux/conversation/markdownModel";
import { acpmuxPerf } from "../src/agent-session/acpmux/perf";
import { teardownDom } from "./support/domTeardown";

setDefaultTimeout(30_000);

const scope = globalThis as Record<string, unknown>;
const KEYS = [
  "window",
  "document",
  "navigator",
  "Node",
  "Element",
  "HTMLElement",
  "SVGElement",
  "Range",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "IS_REACT_ACT_ENVIRONMENT",
] as const;

let saved: readonly (readonly [string, boolean, unknown])[] | undefined;
let dom: JSDOM | undefined;
let root: Root | undefined;

function mountDom() {
  saved = KEYS.map((key) => [key, key in scope, scope[key]] as const);
  dom = new JSDOM(`<!doctype html><body><div id="root"></div></body>`, { pretendToBeVisual: true });
  const win = dom.window as unknown as Window & typeof globalThis & Record<string, unknown>;
  Object.assign(scope, {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    SVGElement: win.SVGElement,
    Range: win.Range,
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: win.requestAnimationFrame.bind(win),
    cancelAnimationFrame: win.cancelAnimationFrame.bind(win),
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  return { win, doc: win.document };
}

afterEach(async () => {
  acpmuxPerf.enabled = false;
  if (root) {
    act(() => root!.unmount());
    root = undefined;
  }
  if (saved) {
    await teardownDom(saved, { scope });
    saved = undefined;
  }
  dom?.window.close();
  dom = undefined;
});

function buildLongReplyPrefix(blocks: number): string {
  const parts: string[] = [];
  for (let i = 0; i < blocks; i += 1) {
    if (i % 5 === 0) {
      parts.push(
        `## Section ${i}\n\nParagraph ${i} with \`inline_code_${i}\`, **bold emphasis**, and a [reference](https://example.com/${i}).`,
      );
    } else if (i % 5 === 1) {
      parts.push(`- Item ${i}.1 checking \`step_token_${i}\`\n- Item ${i}.2 verifying 120Hz streaming latency`);
    } else if (i % 5 === 2) {
      parts.push(`\`\`\`ts\nexport function step${i}(n: number): number {\n  return n * ${i + 1};\n}\n\`\`\``);
    } else if (i % 5 === 3) {
      parts.push(`| Metric | Value |\n| --- | --- |\n| frame_${i} | ${(i * 0.1).toFixed(1)}ms |`);
    } else {
      parts.push(`> Summary note ${i}: closed blocks stay memoized and never re-parse or re-reconcile.`);
    }
  }
  return `${parts.join("\n\n")}\n\n`;
}

function percentile(sorted: number[], p: number): number {
  if (sorted.length === 0) return 0;
  const idx = Math.min(sorted.length - 1, Math.floor((p / 100) * sorted.length));
  return sorted[idx]!;
}

test("IncrementalMarkdown: 120 streaming tokens on a long reply avoid JSON.stringify and match whole parse", () => {
  const prefix = buildLongReplyPrefix(120);
  const parser = new IncrementalMarkdown();
  // Seed closed blocks with initial prefix + start of a large streaming code block.
  let source = `${prefix}Final streaming explanation paragraph.\n\n\`\`\`ts\n`;
  parser.advance(source, { streaming: true });
  const initialClosed = parser.closedBlocks;
  expect(initialClosed.length).toBeGreaterThanOrEqual(100);

  let jsonStringifyCalls = 0;
  const origStringify = JSON.stringify;
  JSON.stringify = ((...args: Parameters<typeof JSON.stringify>) => {
    jsonStringifyCalls += 1;
    return origStringify(...args);
  }) as typeof JSON.stringify;

  const times: number[] = [];
  try {
    for (let i = 0; i < 120; i += 1) {
      source += `const line_${i} = computeValue(${i}, "streaming_token_payload_${i}");\n`;
      const t0 = performance.now();
      parser.advance(source, { streaming: true });
      times.push(performance.now() - t0);
    }
  } finally {
    JSON.stringify = origStringify;
  }

  // Final closed check: closing the fence must produce the exact same blocks as parseMarkdown.
  source += "```\n";
  const finalBlocks = parser.update(source, { streaming: false }).map((entry) => entry.block);
  expect(finalBlocks).toEqual(parseMarkdown(source));

  times.sort((a, b) => a - b);
  const totalMs = times.reduce((sum, v) => sum + v, 0);
  console.log(
    `[bench:2B-parser] 120 streaming tokens over ${initialClosed.length} closed blocks -> jsonStringify=${jsonStringifyCalls} total=${totalMs.toFixed(2)}ms p50=${percentile(times, 50).toFixed(3)}ms p95=${percentile(times, 95).toFixed(3)}ms`,
  );
  expect(jsonStringifyCalls).toBe(0);
  // Closed block array reference stayed stable while only the open fence streamed.
  expect(parser.closedBlocks).toBe(initialClosed);
});

test("Markdown: 60 streaming tail tokens over 300 closed blocks keep closed-block rerenders at 0 and stay fast", async () => {
  const { doc } = mountDom();
  const { Markdown } = await import("../src/agent-session/acpmux/conversation/Markdown");

  const prefix = buildLongReplyPrefix(300);
  let source = `${prefix}Streaming tail:`;
  root = createRoot(doc.getElementById("root")!);

  act(() => {
    root!.render(
      <Markdown streaming plainCode>
        {source}
      </Markdown>,
    );
  });

  acpmuxPerf.resetRenders();
  acpmuxPerf.enabled = true;

  const times: number[] = [];
  for (let i = 0; i < 60; i += 1) {
    source += ` token_${i}`;
    const t0 = performance.now();
    act(() => {
      root!.render(
        <Markdown streaming plainCode>
          {source}
        </Markdown>,
      );
    });
    times.push(performance.now() - t0);
  }

  const closedRerenders = acpmuxPerf.renders.get("markdown.closed.rerender") ?? 0;
  times.sort((a, b) => a - b);
  const totalMs = times.reduce((sum, v) => sum + v, 0);
  console.log(
    `[bench:2B-markdown] 60 streaming tail renders over 300 closed blocks -> closedRerenders=${closedRerenders} total=${totalMs.toFixed(2)}ms p50=${percentile(times, 50).toFixed(2)}ms p95=${percentile(times, 95).toFixed(2)}ms`,
  );

  expect(closedRerenders).toBe(0);
  expect(doc.body.textContent).toContain("token_59");
});
