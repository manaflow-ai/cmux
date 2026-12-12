// cmux-web-test-timeout: 300
// Leo, 2026-12-09: "opening new tab under load i see unthemed empty compoer for a brief second / opening new
// workspaces it shifts the composer a little bit and flickers and there's the same unthemed flicker".
//
// The pane's first paint has the theme's colors. The host sets the theme at document start
// (AgentPanePageHost.swift `bootThemeScript`, `window.__cmuxAgentTheme`) and main.tsx applies it before React
// mounts, so the composer is in the theme from the moment it exists. Before, the `--agent-*` colors came only
// with the host's `theme` event once pane.js had subscribed: the composer's first frames drew on the
// stylesheet's fallbacks, under load for a second or more. Here no `theme` event ever comes, so the page has
// only the document-start theme: the composer's first frame is either in it or unthemed.
//
// Real Chromium from Playwright; CI fails the file when it cannot launch (requireBrowserLane).
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, type Browser } from "playwright";
import { COMPOSER_EDITOR } from "../src/agent-session/acpmux/composerSelectors";
import { BOOT_AGENT_THEME_GLOBAL } from "../src/agent-session/acpmux/bootTheme";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

type FirstSight = { theme: string | undefined; text: string; input: string; page: string; editorColor: string };

/// Colors no stylesheet fallback has, so a match is the boot theme's.
const THEME = {
  isDark: true,
  pageBackground: "rgb(11, 12, 13)",
  surfaceBackground: "rgb(21, 22, 23)",
  inputBackground: "rgb(31, 32, 33)",
  text: "rgb(201, 202, 203)",
  mutedText: "rgb(151, 152, 153)",
  border: "rgb(61, 62, 63)",
};

await requireBrowserLane("agent-pane-first-paint-theme.test.ts", async () => {
  setDefaultTimeout(200_000);
  try {
    await (await chromium.launch({ headless: true })).close();
  } catch {
    console.warn("agent-pane-first-paint-theme: skipping (run `bunx playwright install chromium`)");
    describe.skip("first paint theme", () => test("chromium", () => {}));
    return;
  }
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");

  let daemon: ReturnType<typeof Bun.serve> | undefined;
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  let browser: Browser | undefined;
  const url = () => {
    const { port } = vite!.httpServer!.address() as { port: number };
    const params = new URLSearchParams({ endpoint: `ws://127.0.0.1:${daemon!.port}/`, token: "t" });
    return `http://127.0.0.1:${port}/#${params.toString()}`;
  };
  beforeAll(async () => {
    // A daemon that accepts and answers nothing: the page shows its composer and waits, as under load.
    daemon = Bun.serve({
      port: 0,
      hostname: "127.0.0.1",
      fetch(request, server) {
        return server.upgrade(request, { data: undefined }) ? undefined : new Response("acpmux", { status: 426 });
      },
      websocket: { message() {} },
    });
    vite = await createServer({
      configFile: path.join(webviews, "vite.config.acpmux-pane.mjs"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await vite.listen();
    await warmViteServer(vite, "/");
    browser = await chromium.launch({ headless: true });
  });
  afterAll(async () => {
    await browser?.close();
    await vite?.close();
    void daemon?.stop(true);
  });

  async function firstSight(withTheme: boolean): Promise<FirstSight> {
    const page = await browser!.newPage({ viewport: { width: 900, height: 700 } });
    // The host's document-start script, then a watch that reads the root's colors the moment the composer is
    // first in the document: before its first frame, so what that frame draws.
    if (withTheme)
      await page.addInitScript(({ name, theme }) => ((window as any)[name] = theme), {
        name: BOOT_AGENT_THEME_GLOBAL,
        theme: THEME,
      });
    await page.addInitScript((editor) => {
      const read = () => {
        const found = document.querySelector(editor);
        if (!found || (window as any).firstSight) return;
        const root = getComputedStyle(document.documentElement);
        (window as any).firstSight = {
          theme: document.documentElement.dataset.theme,
          text: root.getPropertyValue("--agent-text").trim(),
          input: root.getPropertyValue("--agent-input-bg").trim(),
          page: root.getPropertyValue("--agent-page-bg").trim(),
          editorColor: getComputedStyle(found).color,
        };
      };
      new MutationObserver(read).observe(document, { childList: true, subtree: true });
    }, COMPOSER_EDITOR);
    for (let attempt = 1; ; attempt++) {
      try {
        await page.goto(url());
        await page.waitForFunction(() => (window as any).firstSight, undefined, { timeout: 30_000 });
        break;
      } catch (error) {
        if (attempt === 3) throw error;
      }
    }
    const sight = (await page.evaluate(() => (window as any).firstSight)) as FirstSight;
    console.log(`first-paint-theme ${withTheme ? "boot theme" : "no theme"}: ${JSON.stringify(sight)}`);
    await page.close();
    return sight;
  }

  test("the composer's first frame has the boot theme's colors", async () => {
    const sight = await firstSight(true);
    expect(sight.theme).toBe("dark");
    expect(sight.text).toBe(THEME.text);
    expect(sight.input).toBe(THEME.inputBackground);
    expect(sight.page).toBe(THEME.pageBackground);
  });

  test("with no boot theme the page still draws (the theme event themes it later)", async () => {
    const sight = await firstSight(false);
    expect(sight.text).not.toBe(THEME.text);
  });
});
