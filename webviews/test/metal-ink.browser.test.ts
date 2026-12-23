// The app's Metal transcript draws a fence and an edit in the colours the page's own cards have: the page reads them
// from its highlight workers for an ask (metalRows/ink.ts) and sends them as slots of the terminal's palette. Drawn
// beside the page's cards in a real browser (browser/metal-ink.harness.tsx), character by character, in both themes.
// It draws an equation as KaTeX lays it out here (metalRows/mathLayout.ts): beside the page's own, pixel by pixel.
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, webkit, type Browser, type Page } from "playwright";
import type { InkEdit, MetalInkPage } from "./browser/metal-ink.harness";
import { blockAt } from "../src/agent-session/acpmux/metalRows/md/place";
import type { MathAsk } from "../src/agent-session/acpmux/metalRows/asked";
import type { MetalInk, MetalMath, MetalRow } from "../src/agent-session/acpmux/metalRows/schema";
import { devHighlightWorker } from "./support/devHighlightWorker";
import { probeEngineOrSkip, requireBrowserLane } from "./support/requireBrowserLane";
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
        const color = style ? slot(style - 1) : PLAIN;
        for (const char of line.slice(from, to)) chars.push(`${char} ${color}`);
        from = to;
      };
      for (let left = runs[next++] ?? 0; left > 0; left -= 1) put(from + runs[next++]!, runs[next++]!);
      put(line.length, 0);
      return chars.join("\n");
    });
  }

  const block = (tex: string): MathAsk => ({ tex, block: true });
  /// Every kind of ink: glyphs of each font, rules, borders, fills, outlines, strokes, colours, numbers.
  const EQUATIONS: MathAsk[] = [
    { tex: "a^2+b^2=c^2" },
    { tex: "\\alpha_i \\le \\beta_{i+1}" },
    { tex: "\\mathbb{R}^n,\\ \\mathcal{L},\\ \\mathfrak{g},\\ \\text{for \\textbf{all} \\textit{odd} } n" },
    block("x=\\frac{-b\\pm\\sqrt{b^2-4ac}}{2a}"),
    block("\\sum_{i=1}^{n} i^2=\\left(\\int_0^\\infty e^{-x^2}\\,dx\\right)^{3}"),
    block("\\begin{pmatrix}1&2\\\\3&4\\\\5&6\\\\7&8\\\\9&0\\end{pmatrix}\\begin{bmatrix}x\\\\y\\end{bmatrix}"),
    block("|x|=\\begin{cases}x&x\\ge 0\\\\-x&x<0\\end{cases}"),
    block("\\overbrace{a+b+c}^{3}+\\underbrace{d+e}_{2}+\\underline{f}+\\overline{g}"),
    block("\\boxed{E=mc^2}+\\cancel{x}+\\widehat{abc}"),
    block("\\overrightarrow{AB}+\\sqrt[3]{\\frac{1}{\\sqrt{2}}}"),
    // Wider than the column.
    block("\\boxed{E=mc^2}+\\cancel{x}+\\widehat{abc}+\\overrightarrow{AB}+\\sqrt[3]{\\frac{1}{\\sqrt{2}}}"),
    block("a=b+c\\\\d=\\sqrt{\\frac{e}{f}}+g"),
    block("\\begin{array}{c|c}a&b\\\\\\hline d&e\\end{array}"),
    block("\\color{red}{x}+\\textcolor{#0000ff}{\\frac{1}{y}}+\\fcolorbox{green}{yellow}{$z$}"),
    block("E=mc^2\\tag{7}"),
    block("\\begin{align}f(x)&=(x+1)^2\\\\&=x^2+2x+1\\end{align}"),
  ];
  const DASHED = block("\\begin{array}{c:c}a&b\\\\\\hdashline d&e\\end{array}");
  const BROKEN = block("\\frac{1");
  const written = ({ tex, block }: MathAsk) => (block ? `$$\n${tex}\n$$` : `Here $${tex}$ stands.`);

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
    // Glyphs in their own outlines, as the app draws them.
    browser = await chromium.launch({ headless: true, args: ["--font-render-hinting=none"] });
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
    for (const card of app) expect(new Set(card.join("\n").match(/rgb\([^)]*\)/g)).size).toBeGreaterThan(2);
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

  /// What part of the solid pixels of each of two pictures has none of its colour within `radius` of its place in the other.
  const apart = (page: Page, pictures: string[], radius: number) =>
    page.evaluate(
      async ([pictures, radius]) => {
        const [one, other] = await Promise.all(
          pictures.map(async (picture) => {
            const image = await createImageBitmap(await (await fetch(`data:image/png;base64,${picture}`)).blob());
            const pen = new OffscreenCanvas(image.width, image.height).getContext("2d")!;
            pen.drawImage(image, 0, 0);
            return pen.getImageData(0, 0, image.width, image.height);
          }),
        );
        const missing = (from: ImageData, to: ImageData) => {
          let solid = 0;
          let lone = 0;
          for (let at = 0; at < from.data.length; at += 4) {
            const color = from.data.subarray(at, at + 3);
            if (Math.min(...color) > 40) continue;
            solid += 1;
            const x = (at / 4) % from.width;
            const y = Math.floor(at / 4 / from.width);
            let found = false;
            for (let v = Math.max(0, y - radius); !found && v <= Math.min(to.height - 1, y + radius); v += 1)
              for (let u = Math.max(0, x - radius); !found && u <= Math.min(to.width - 1, x + radius); u += 1) {
                const there = (v * to.width + u) * 4;
                found = [0, 1, 2].every((part) => Math.abs(color[part]! - to.data[there + part]!) < 60);
              }
            if (!found) lone += 1;
          }
          return solid ? lone / solid : 1;
        };
        return Math.max(missing(one!, other!), missing(other!, one!));
      },
      [pictures, radius] as const,
    );

  // Pixels of a text of 100 px. Chromium rounds a font's height at each size an equation has it in; the app's page does not.
  for (const [name, engine, radius] of [
    ["chromium", chromium, 3],
    ["webkit", webkit, 2],
  ] as const) {
    if (!(await probeEngineOrSkip(`metal-ink.browser.test.ts (${name})`, name, engine))) continue;
    test(`${name}: an equation drawn from its layout is the page's own, and one that streams in comes with it`, async () => {
      const own = name === "chromium" ? browser! : await engine.launch({ headless: true });
      const page = await own.newPage({ viewport: { width: 1_800, height: 1_000 } });
      const { port } = vite!.httpServer!.address() as { port: number };
      await page.goto(`http://127.0.0.1:${port}/test/browser/metal-ink.html`);
      await page.waitForFunction(() => "__metalInk" in window);
      const asks = [...EQUATIONS, DASHED, BROKEN];
      // Asked for before the page drew an equation, whose fonts are not loaded then.
      await page.evaluate(() => (window as any).__metalInk.show([], "Planted."));
      const answers: MetalMath[] = await page.evaluate((asks) => (window as any).__metalInk.math(asks), asks);
      const reply = asks.map(written).join("\n\n");
      await page.evaluate((reply) => (window as any).__metalInk.show([], "Planted.", reply), reply);
      const rows = JSON.stringify(await inPage(page, (ink) => ink.rows()));
      for (const { tex } of asks) expect(rows).toContain(JSON.stringify(tex));
      await page.waitForFunction((count) => document.querySelectorAll(".katex").length >= count, asks.length - 1);

      expect(answers.at(-1)).toEqual(BROKEN);
      const dashed = answers.at(-2)!.ink!.flatMap(({ r = [] }) => r);
      expect(dashed.map((rule) => rule[4])).toEqual([1, 1]);
      const picture = async (ask: MathAsk, answer?: MetalMath) => {
        await page.evaluate(([ask, answer]) => (window as any).__metalInk.sheet(ask, 100, 1_700, answer), [
          ask,
          answer,
        ] as const);
        const shot = await page.screenshot();
        const { CMUX_HOVER_CAPTURE_DIR: shots } = process.env;
        const file = `math-${name}-${EQUATIONS.indexOf(ask)}-${answer ? "app" : "page"}.png`;
        if (shots) await Bun.write(path.join(shots, file), shot);
        return shot.toString("base64");
      };
      const off: Record<string, number> = {};
      for (const [at, ask] of EQUATIONS.entries()) {
        const page_ = await picture(ask);
        off[ask.tex] = await apart(page, [page_, await picture(ask, answers[at])], radius);
      }
      console.log(name, off);
      for (const [tex, part] of Object.entries(off)) expect(part, tex).toBeLessThan(0.002);
      // Another place of one glyph is seen, by 4% of the text's size.
      const moved = structuredClone(answers[0]!);
      const run = moved.ink!.flatMap(({ g = [] }) => g).at(-1)!;
      run[2] += 40;
      const seen = await apart(page, [await picture(EQUATIONS[0]!), await picture(EQUATIONS[0]!, moved)], radius);
      expect(seen).toBeGreaterThan(0.01);

      const next = block("y=\\frac{1}{x}");
      await page.evaluate(
        ([...replies]) => (window as any).__metalInk.show([], ...replies),
        ["Planted.", reply, `One more.\n\n${written(next)}`],
      );
      await page.waitForFunction(
        (tex) => JSON.stringify((window as any).__metalInk.rows()).includes(JSON.stringify(tex)),
        next.tex,
      );
      const sent = await inPage(page, (ink) => ink.equations());
      expect(sent.find(({ tex }) => tex === next.tex)?.ink?.length).toBeGreaterThan(0);
      await page.close();
      if (own !== browser) await own.close();
    });
  }
});
