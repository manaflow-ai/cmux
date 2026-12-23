// The app's Metal transcript draws a fence and an edit in the colours the page's own cards have: the page reads them
// from its highlight workers for an ask (metalRows/ink.ts) and sends them as slots of the terminal's palette. Drawn
// beside the page's cards in a real browser (browser/metal-ink.harness.tsx), character by character, in both themes.
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, type Browser, type Page } from "playwright";
import type { InkEdit, MetalInkPage } from "./browser/metal-ink.harness";
import { blockAt } from "../src/agent-session/acpmux/metalRows/md/place";
import type { MetalInk, MetalRow } from "../src/agent-session/acpmux/metalRows/schema";
import { devHighlightWorker } from "./support/devHighlightWorker";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

await requireBrowserLane("metal-ink.browser.test.ts", async () => {
  const FENCE = "```";
  const fence = (lang: string, ...lines: string[]) => [`${FENCE}${lang}`, ...lines, FENCE].join("\n");
  const REPLY = [
    "The beds in code:",
    fence(
      "swift",
      "// Two rows, an arm apart.",
      "let beds = [4, 7]",
      "",
      "func water(_ bed: Int) -> String {",
      '  "wet"',
      "}",
    ),
    "- The same as data:",
    fence("yaml", "north: # the shade", "  oaks: 4", "  name: 'Old 🌳 bed'").replace(/^/gm, "  "),
    fence("markdown", "# Beds", "", "- **north**, *the shade*", "> with `oaks`"),
    "No colours here:",
    fence("", "water the beds"),
  ].join("\n\n");
  const EDITS: InkEdit[] = [
    {
      path: "/garden/beds.ts",
      from: 'const north = 2; // oaks\nconst south = "sun";\nexport { north };\n',
      to: 'const north = 3; // oaks\nconst south = "sun";\nconst pond = null;\nexport { north };\n',
    },
  ];

  const PLAIN = "rgb(1, 2, 3)";
  const slot = (n: number) => `rgb(${100 + n}, 0, 0)`;

  /// The lines of `row`'s code at `at`, as the app draws them.
  const linesOf = (row: MetalRow, at: string): string[] => {
    const block = blockAt(row.md, at);
    if (block?.b === "c") return block.code.split("\n");
    const drawn = row.text!.split("\n").filter((line) => /^[-+ ]/.test(line) && !/^(?:---|\+\+\+) /.test(line));
    return drawn.map((line) => line.slice(1));
  };

  /// What the app draws of an answer, in the harness's `drawn` form.
  function painted(row: MetalRow, { at, runs }: MetalInk): string[] {
    let next = 0;
    return linesOf(row, at).map((line) => {
      const chars: string[] = [];
      let from = 0;
      const put = (to: number, style: number) => {
        const color = style % 32 ? slot((style % 32) - 1) : PLAIN;
        const look = `${color}${style & 32 ? " italic" : ""}${style & 64 ? " bold" : ""}`;
        for (const char of line.slice(from, to)) chars.push(`${char} ${look}`);
        from = to;
      };
      for (let left = runs[next++] ?? 0; left > 0; left -= 1) put(from + runs[next++]!, runs[next++]!);
      put(line.length, 0);
      return chars.join("\n");
    });
  }

  setDefaultTimeout(120_000);
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  let browser: Browser | undefined;
  beforeAll(async () => {
    vite = await createServer({
      root: webviews,
      configFile: path.join(webviews, "vite.config.ts"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
      plugins: [devHighlightWorker()],
    });
    await vite.listen();
    await warmViteServer(vite, "/test/browser/metal-ink.html");
    browser = await chromium.launch({ headless: true });
  });
  afterAll(async () => {
    await browser?.close();
    await vite?.close();
  });

  const inPage = <Out>(page: Page, run: (ink: MetalInkPage) => Out | Promise<Out>) =>
    page.evaluate(`(${run.toString()})(window.__metalInk)`) as Promise<Out>;

  test("a fence and an edit have the colours of the page's own cards, in both themes from one answer", async () => {
    const page = await browser!.newPage({ viewport: { width: 900, height: 2_400 } });
    const { port } = vite!.httpServer!.address() as { port: number };
    await page.goto(`http://127.0.0.1:${port}/test/browser/metal-ink.html`);
    await page.waitForFunction(() => "__metalInk" in window);
    const theme = [["--agent-text", PLAIN], ...Array.from({ length: 16 }, (_, n) => [`--agent-ansi-${n}`, slot(n)])];
    await page.evaluate((colors) => {
      for (const [name, color] of colors) document.documentElement.style.setProperty(name!, color!);
    }, theme);
    await page.evaluate(([edits, reply]) => (window as any).__metalInk.show(edits, reply), [EDITS, REPLY] as const);
    const shut = (rows: MetalRow[]) => rows.find((row) => /^(?:head|line)$/.test(row.k) && row.toggle && !row.open);
    for (
      let row = shut(await inPage(page, (ink) => ink.rows()));
      row;
      row = shut(await inPage(page, (ink) => ink.rows()))
    )
      await page.evaluate((id) => (window as any).__metalInk.press(id), row.id);

    const rows = await inPage(page, (ink) => ink.rows());
    const edit = rows.find((row) => row.k === "diff")!;
    const reply = rows.find((row) => row.k === "text" && row.md)!;
    // The swift fence, the yaml in the list's item, the markdown, and the one with no language.
    const places = ["1", "2.0.0", "3", "5"];
    for (const at of places) expect(blockAt(reply.md, at)).toMatchObject({ b: "c" });
    const asks = [{ id: edit.id, at: "" }, ...places.map((at) => ({ id: reply.id, at })), { id: "gone", at: "0" }];
    const answers: MetalInk[] = await page.evaluate((asks) => (window as any).__metalInk.ink(asks), asks);
    expect(answers.slice(-2)).toEqual([
      { id: reply.id, at: "5", n: "water the beds".length, runs: [] },
      { id: "gone", at: "0", n: 0, runs: [] },
    ]);
    expect(answers[0]!.n).toBe(edit.text!.length);

    const app = answers.slice(0, 4).map((ink) => painted(ink.at === "" ? edit : reply, ink));
    // More than one colour in each, a slant and a weight in the Markdown.
    for (const card of app) expect(new Set(card.join("\n").match(/rgb\([^)]*\)/g)).size).toBeGreaterThan(2);
    expect(app[3]!.join("\n")).toMatch(/ bold(?:\n[^]*)? italic/);
    for (const name of ["dark", "light"]) {
      await page.evaluate((name) => void (document.documentElement.dataset.theme = name), name);
      const colored = "diffs-container [data-line] span[style]";
      await page.waitForFunction((cards) => document.querySelectorAll("diffs-container").length === cards, 5);
      await page.locator(colored).first().waitFor();
      await page.waitForFunction(() =>
        [...document.querySelectorAll("diffs-container")]
          .slice(0, 4)
          .every((card) => card.shadowRoot!.querySelector("[data-line] span[style]")),
      );
      expect((await inPage(page, (ink) => ink.drawn())).slice(0, 4), name).toEqual(app);
    }
    await page.close();
  });
});
