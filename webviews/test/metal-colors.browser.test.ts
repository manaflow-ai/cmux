// l10n-allow-file: an invented theme for a test, not shipped UI.
// The app's Metal transcript draws the theme the page has: the page reads each colour the app draws through its own
// stylesheets (metalRows/colors.ts) and sends them with a list's first batch, and again once they change. Real WebKit, the
// app's engine, on the pane's CSS (browser/metal-colors.harness.tsx), the theme applied as the host applies it. The default
// themes' colours are recorded for the app's own tables (MetalTranscript/page-colors.json, PageColorsTests.swift);
// PAGE_COLORS_RECORD=1 writes them again. The chat's look (metalRows/look.ts) goes the same way: told with a list's first
// batch once the page has the host's display, and again once it changes.
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import fs from "node:fs";
import path from "node:path";
import { webkit, type Browser, type Page } from "playwright";
import { readWebThemeBootstrap } from "../dev-server/galleryHost";
import { PAGE_COLOR_ROLES } from "../src/agent-session/acpmux/metalRows/colors";
import { fontFamilies } from "../src/agent-session/acpmux/metalRows/look";
import type { MetalColors } from "../src/agent-session/acpmux/metalRows/schema";
import { TERMINAL_FONT_FALLBACK_STACK } from "../src/appearance";
import { parseComputedColor } from "../src/backdrop";
import { parseGhosttyTheme, type GhosttyTheme } from "../src/gallery/theme/ghostty";
import { agentPaneTheme, themeTokens, webThemePayload } from "../src/gallery/theme/web";
import { MOTION_MS } from "../src/motion/scale.generated";
import { deriveAppTheme } from "../src/theme/appTheme";
import type { MetalColorsPage } from "./browser/metal-colors.harness";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

await requireBrowserLane("metal-colors.browser.test.ts", async () => {
  setDefaultTimeout(120_000);
  const webviews = path.resolve(import.meta.dir, "..");
  const FIXTURE = path.resolve(webviews, "../Packages/macOS/CmuxNext/Tests/Fixtures/MetalTranscript/page-colors.json");
  const THEMES = path.resolve(webviews, "../Resources/ghostty/themes");
  const ghostty = (name: string) => parseGhosttyTheme(name, fs.readFileSync(path.join(THEMES, name), "utf8"))!;
  const DARK = ghostty("Apple System Colors");
  const LIGHT = ghostty("Apple System Colors Light");
  /** A warm paper, invented for this test. */
  const PAPER = parseGhosttyTheme(
    "Warm Paper",
    "background = #f4ecdc\nforeground = #3b3026\nselection-background = #d9c7a3\npalette = 4=#2f5f8a\npalette = 12=#3a6ea5\n",
  )!;
  const NAMES = PAGE_COLOR_ROLES.map(([name]) => name).filter((name) => !name.startsWith("_"));

  /** What the host applies for `theme` (AgentPaneTheme.swift `script`); `seeThrough`: the window is translucent, its
   * page clear (AgentPaneTheme.pageColor). */
  const payloads = (theme: GhosttyTheme, seeThrough = false, transition = "0ms", fontFamily?: string) => {
    const tokens = themeTokens(theme);
    const web = webThemePayload(tokens, deriveAppTheme(theme, "neutral"), seeThrough, { fontFamily });
    return {
      web: { ...web, transition: { ...web.transition, duration: transition } },
      agent: agentPaneTheme(tokens, false, seeThrough),
    };
  };

  const { createServer } = await import("vite");
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  let browser: Browser | undefined;
  beforeAll(async () => {
    vite = await createServer({
      root: webviews,
      configFile: path.join(webviews, "vite.config.ts"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await vite.listen();
    await warmViteServer(vite, "/test/browser/metal-colors.html");
    browser = await webkit.launch({ headless: true });
  });
  afterAll(async () => {
    await browser?.close();
    await vite?.close();
  });

  const inPage = <Out>(page: Page, run: (colors: MetalColorsPage) => Out | Promise<Out>) =>
    page.evaluate(`(${run.toString()})(window.__metalColors)`) as Promise<Out>;

  /** The harness with the web theme's bootstrap in place, as the app's document-start script puts it. */
  async function open(): Promise<Page> {
    const page = await browser!.newPage({ viewport: { width: 900, height: 700 } });
    await page.addInitScript({ content: readWebThemeBootstrap() });
    const { port } = vite!.httpServer!.address() as { port: number };
    await page.goto(`http://127.0.0.1:${port}/test/browser/metal-colors.html`);
    await page.waitForFunction(() => "__metalColors" in window);
    return page;
  }

  /** `fontFamily`: the terminal's font, which the theme's payload carries. */
  const apply = (page: Page, theme: GhosttyTheme, seeThrough = false, transition = "0ms", fontFamily?: string) =>
    page.evaluate(
      ({ web, agent }) => (window as any).__metalColors.theme(web, agent),
      payloads(theme, seeThrough, transition, fontFamily),
    );

  const drawn = new Map<string, MetalColors>();
  /** The colours of a chat drawn in `theme`, from the first batch of its list. */
  async function colorsIn(theme: GhosttyTheme, seeThrough = false): Promise<MetalColors> {
    const key = `${theme.name} ${seeThrough}`;
    const known = drawn.get(key);
    if (known) return known;
    const page = await open();
    try {
      await apply(page, theme, seeThrough);
      await inPage(page, (app) => app.show());
      const batches = await inPage(page, (app) => app.batches());
      expect(batches[0]!.colors, "the first batch carries them").toBeDefined();
      drawn.set(key, batches[0]!.colors!);
      return batches[0]!.colors!;
    } finally {
      await page.close();
    }
  }

  /** Each channel within `slack` of the other's, in 0-255 (alpha in 0-1 scaled the same). */
  const near = (a: readonly number[], b: readonly number[], slack: number) =>
    a.length === 4 &&
    b.length === 4 &&
    a.every((value, at) => Math.abs((value - b[at]!) * (at === 3 ? 255 : 1)) <= slack);

  test("the default themes: every colour resolves, as recorded for the app's tables", async () => {
    const dark = await colorsIn(DARK);
    const light = await colorsIn(LIGHT);
    expect(dark.dark).toBe(true);
    expect(light.dark).toBe(false);
    expect(Object.keys(dark.roles)).toEqual(NAMES);
    expect(Object.keys(light.roles)).toEqual(NAMES);
    // Opaque over an opaque page: whatever is drawn over it.
    expect(dark.roles.page).toEqual([30, 30, 30, 1]);
    expect(light.roles.page).toEqual([254, 255, 255, 1]);
    expect(dark.roles.selection).toEqual([63, 99, 139, 1]);
    const recorded = { light: light.roles, dark: dark.roles };
    console.log(`PAGE-COLORS ${JSON.stringify(recorded)}`);
    if (process.env.PAGE_COLORS_RECORD === "1") fs.writeFileSync(FIXTURE, `${JSON.stringify(recorded, null, 2)}\n`);
    const fixture = JSON.parse(fs.readFileSync(FIXTURE, "utf8")) as typeof recorded;
    for (const scheme of ["light", "dark"] as const)
      for (const name of NAMES)
        expect(near(recorded[scheme][name]!, fixture[scheme][name] ?? [], 0.01), `${scheme} ${name}`).toBe(true);
    expect(Object.keys(fixture.dark)).toEqual(NAMES);
  });

  test("a warm paper in a translucent window: the theme's own colours, the page clear under them", async () => {
    const paper = await colorsIn(PAPER, true);
    const ink = [0x3b, 0x30, 0x26] as const;
    expect(paper.dark).toBe(false);
    expect(Object.keys(paper.roles)).toEqual(NAMES);
    // The page paints nothing: the window shows through it, so what is drawn over it keeps its own alpha.
    expect(paper.roles.page![3]).toBe(0);
    expect(near(paper.roles.text!, [...ink, 1], 0.01)).toBe(true);
    expect(near(paper.roles.card!, [...ink, 0.04], 0.01)).toBe(true);
    expect(near(paper.roles.selection!, [0xd9, 0xc7, 0xa3, 1], 0.01)).toBe(true);
    // What the theme's ink and paper make differs from the default light theme's.
    const light = await colorsIn(LIGHT);
    const own = ["page", "text", "muted", "card", "cardRing", "bubble", "link", "selection"];
    expect(own.filter((name) => near(paper.roles[name] ?? [], light.roles[name] ?? [], 1))).toEqual([]);
  });

  test("a popover is the page's opaque one where there is no glass, and is told again as that changes", async () => {
    const page = await open();
    try {
      await apply(page, DARK);
      await inPage(page, (app) => app.show());
      await inPage(page, () => document.documentElement.toggleAttribute("data-reduce-transparency", true));
      await inPage(page, (app) => app.colored(2));
      const popup = await inPage(page, () => {
        const shown = document.querySelector(".acpmux-shell")!.appendChild(document.createElement("div"));
        shown.className = "ui-tooltip ui-glass";
        const { backgroundColor } = getComputedStyle(shown);
        shown.remove();
        return backgroundColor;
      });
      const sent = await inPage(page, (app) => app.batches().flatMap((batch) => (batch.colors ? [batch.colors] : [])));
      const [glass, opaque] = sent.map((colors) => colors.roles.popover!);
      const { r, g, b, a } = parseComputedColor(popup)!;
      expect(near(opaque!, [r, g, b, a], 0.01), `${popup} ${opaque!.join()}`).toBe(true);
      expect(near(glass!, opaque!, 1), "another fill than the glass's").toBe(false);
    } finally {
      await page.close();
    }
  });

  test("a theme change sends its colours once, after its transition, and nothing again while they stand", async () => {
    const page = await open();
    try {
      await apply(page, DARK);
      await inPage(page, (app) => app.show());
      const first = await inPage(page, (app) => app.batches().filter((batch) => batch.colors).length);
      expect(first).toBe(1);
      await apply(page, LIGHT, false, `${MOTION_MS.micro}ms`);
      await inPage(page, (app) => app.colored(2));
      const sent = await inPage(page, (app) => app.batches().flatMap((batch) => (batch.colors ? [batch.colors] : [])));
      expect(sent.map((colors) => colors.dark)).toEqual([true, false]);
      // The colours the theme settled on, not one on the way.
      const light = await colorsIn(LIGHT);
      for (const name of NAMES) expect(near(sent[1]!.roles[name]!, light.roles[name]!, 0.01), name).toBe(true);
      // The same theme again, then the next turn: its batches have rows and no colours, and none came between.
      await apply(page, LIGHT, false, `${MOTION_MS.micro}ms`);
      const next = await inPage(page, (app) => app.more());
      expect(next.some((batch) => batch.ops.length > 0)).toBe(true);
      expect(next.filter((batch) => batch.colors)).toEqual([]);
      expect(await inPage(page, (app) => app.batches().filter((batch) => batch.colors).length)).toBe(2);
    } finally {
      await page.close();
    }
  });

  // The chat's look (metalRows/look.ts): what the person's display asks of the app's rows.
  /** The code face with no terminal font: the stylesheet's own (conversation.css --cv-mono-default). */
  const STACK = ["ui-monospace", "SF Mono", "Menlo", "monospace"];
  /** The terminal font's families after its own (appearance.ts codeFontFamily). */
  const TERMINAL = fontFamilies(TERMINAL_FONT_FALLBACK_STACK);

  /** A page with the chat's first turn drawn in the default dark theme, after the host's first `display`. */
  async function looking(): Promise<Page> {
    const page = await open();
    await apply(page, DARK);
    await inPage(page, (app) => app.show());
    await inPage(page, (app) => app.display({}));
    await inPage(page, (app) => app.looked(1));
    return page;
  }

  /** The host's `display` event, `values` its keys, and the look the app is told of it (`count` looks in all by then). */
  const display = (page: Page, values: Record<string, unknown>, count: number) =>
    page.evaluate(
      async ({ values, count }) => {
        const app = (window as any).__metalColors as MetalColorsPage;
        app.display(values);
        await app.looked(count);
        return app.looks().at(-1)!;
      },
      { values, count },
    );

  test("the look: told once the page has the display, plain by default, and nothing more while it stands", async () => {
    const page = await open();
    try {
      await apply(page, DARK);
      await inPage(page, (app) => app.show());
      // Before the host's first display the page draws the defaults without knowing they are the person's: it says
      // nothing of the look, so nothing claims it is not plain.
      expect(await inPage(page, (app) => app.looks())).toEqual([]);
      expect(await display(page, {}, 1)).toEqual({ plain: true, mono: STACK });
      // The same display, the same theme, then the next turn: its batches carry no look, and none came between.
      await inPage(page, (app) => app.display({}));
      await apply(page, DARK);
      const next = await inPage(page, (app) => app.more());
      expect(next.some((batch) => batch.ops.length > 0)).toBe(true);
      expect(next.filter((batch) => batch.look)).toEqual([]);
      expect(await inPage(page, (app) => app.looks())).toHaveLength(1);
    } finally {
      await page.close();
    }
  });

  test("another code font changes the look's code face and nothing else", async () => {
    const page = await looking();
    try {
      // The terminal's font, with the host's theme (the shared web theme's `terminal.fontFamily`, then the pane's).
      await apply(page, DARK, false, "0ms", "Mono Garden");
      await inPage(page, (app) => app.looked(2));
      expect((await inPage(page, (app) => app.looks()))[1]).toEqual({
        plain: true,
        mono: ["Mono Garden", ...TERMINAL],
      });
      // The chat's own code font, in front of it (chatDisplay.ts --cv-mono).
      const own = await display(page, { "agentPane.display.code.family": "Fern Code" }, 3);
      expect(own).toEqual({ plain: true, mono: ["Fern Code", "Mono Garden", ...TERMINAL] });
    } finally {
      await page.close();
    }
  });

  test("the column: the person's width in px, 0 for Full Width, none at the default", async () => {
    const page = await looking();
    try {
      expect(await display(page, { "agentPane.display.width": 960 }, 2)).toEqual({
        plain: true,
        column: 960,
        mono: STACK,
      });
      const full = { "agentPane.display.width": 960, "agentPane.display.fullWidth": true };
      expect(await display(page, full, 3)).toEqual({ plain: true, column: 0, mono: STACK });
      expect(await display(page, {}, 4)).toEqual({ plain: true, mono: STACK });
    } finally {
      await page.close();
    }
  });

  test("a size or a font of the person's own is not plain, and back to the default it is again, in the same list", async () => {
    const page = await looking();
    try {
      expect((await display(page, { "agentPane.display.font.size": 16 }, 2)).plain).toBe(false);
      expect((await display(page, {}, 3)).plain).toBe(true);
      expect((await display(page, { "agentPane.display.font.preset": "serif" }, 4)).plain).toBe(false);
      expect((await display(page, {}, 5)).plain).toBe(true);
      const told = await inPage(page, (app) => app.batches().filter((batch) => batch.look));
      expect(told.map((batch) => batch.look!.plain)).toEqual([true, false, true, false, true]);
      expect(new Set(told.map((batch) => batch.g)).size).toBe(1);
    } finally {
      await page.close();
    }
  });
});
