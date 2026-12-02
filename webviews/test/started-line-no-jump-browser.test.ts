// l10n-allow-file: test fixtures.
// Leo, 2026-11-24, on a "started working" line that read "Unfuck sideba…" in a lit, outlined chip,
// then "Unfuck sidebar group lo… and Analyze Lucas's Claude bottlene…" a moment later: "this is
// pretty weird? it was collasped then expanded? idk". A name already on the line keeps its width when
// a second subagent joins it, a lone name is not cut while the row has room, the later names give way
// first when it runs short, and a chip drawn under a resting pointer is not lit. Real Chromium on the
// pane's CSS (browser/started-line-no-jump.html).
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, type Browser, type Page } from "playwright";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

await requireBrowserLane("started-line-no-jump-browser.test.ts", async () => {
  setDefaultTimeout(120_000);
  const { createServer } = await import("vite");
  let vite: Awaited<ReturnType<typeof createServer>>;
  let browser: Browser | undefined;
  let page: Page;
  beforeAll(async () => {
    const root = path.resolve(import.meta.dir, "..");
    vite = await createServer({
      root,
      configFile: path.join(root, "vite.config.ts"),
      server: { port: 0, host: "127.0.0.1" },
      logLevel: "error",
    });
    await vite.listen();
    await warmViteServer(vite, "/test/browser/started-line-no-jump.html");
    browser = await chromium.launch({ headless: true });
    page = await browser.newPage({ viewport: { width: 900, height: 300 } });
    const port = (vite.httpServer!.address() as { port: number }).port;
    await page.goto(`http://127.0.0.1:${port}/test/browser/started-line-no-jump.html`);
    await page.waitForFunction(() => document.documentElement.dataset.harnessReady === "true");
  });
  afterAll(async () => {
    await browser?.close();
    await vite?.close();
  });

  const chips = (count: number, width: number, short = false) =>
    page.evaluate(
      ([count, width, short]) => {
        (window as unknown as { show(count: number, width: number, short: boolean): void }).show(count, width, short);
        return [...document.querySelectorAll<HTMLElement>(".cv-subagent-started__name")].map((chip) => {
          const label = chip.querySelector<HTMLElement>(".cv-agent-tag__label")!;
          return {
            left: Math.round(chip.getBoundingClientRect().left),
            width: Math.round(chip.getBoundingClientRect().width),
            cut: label.scrollWidth > label.clientWidth,
            em: parseFloat(getComputedStyle(chip).fontSize),
          };
        });
      },
      [count, width, short] as const,
    );

  describe("a subagent start line", () => {
    test("a name keeps its place and width when a second subagent joins the line", async () => {
      const lone = await chips(1, 640);
      const pair = await chips(2, 640);
      expect(pair).toHaveLength(2);
      expect(pair[0]!.left).toBe(lone[0]!.left);
      expect(pair[0]!.width).toBe(lone[0]!.width);
      // Cut at its own cap (16em), never at a share of its own words.
      expect(lone[0]!.width).toBeGreaterThanOrEqual(Math.floor(15.5 * lone[0]!.em));
    });

    test("a short row cuts the later name first", async () => {
      // Room for the first name whole and a few words of the second.
      const lone = await chips(1, 520);
      const pair = await chips(2, 520);
      expect(pair[0]!.width).toBe(lone[0]!.width);
      expect(pair[1]!.cut).toBe(true);
      // Too short for both: each keeps its few words, the later no wider than the first.
      const tight = await chips(2, 360);
      expect(tight[1]!.width).toBeLessThanOrEqual(tight[0]!.width);
      const row = await page.getByTestId("row").evaluate((node) => {
        const sentence = node.querySelector<HTMLElement>(".cv-agent-activity__sentence")!;
        return { right: sentence.getBoundingClientRect().right, edge: node.getBoundingClientRect().right };
      });
      expect(row.right).toBeLessThanOrEqual(row.edge + 0.5);
    });

    // Leo, 2026-11-22, on "Foxtrot ▯ and Golf ▯ starte" over his steer: it should not draw like this. A name shorter than the floor is as wide as its
    // words, and the sentence ends whole while the row has room.
    test("short names are as wide as their words and the line ends whole", async () => {
      const pair = await chips(2, 600, true);
      expect(pair).toHaveLength(2);
      for (const chip of pair) expect(chip.cut).toBe(false);
      const line = await page.getByTestId("row").evaluate((node) => {
        const sentence = node.querySelector<HTMLElement>(".cv-agent-activity__sentence")!;
        const words = [...node.querySelectorAll<HTMLElement>(".cv-subagent-started__name .cv-agent-tag__label")];
        const chips = [...node.querySelectorAll<HTMLElement>(".cv-subagent-started__name")];
        return {
          cut: sentence.scrollWidth > sentence.clientWidth + 0.5,
          text: sentence.textContent,
          slack: chips.map((chip, index) => {
            const pad =
              parseFloat(getComputedStyle(chip).paddingLeft) + parseFloat(getComputedStyle(chip).paddingRight);
            return chip.getBoundingClientRect().width - pad - words[index]!.scrollWidth;
          }),
        };
      });
      expect(line.text).toBe("Foxtrot and Golf started working");
      expect(line.cut).toBe(false);
      for (const slack of line.slack) expect(Math.abs(slack)).toBeLessThanOrEqual(1);
    });

    // Lucas, 2026-11-28, on "Test subagent one and Test subagent two finished": the first name's pill
    // was cut on its left and a mark's star at its corner. Every name's pill and every badge draws
    // inside the line's clip box, and each name's words sit 8px from what comes before them.
    test("a finished line draws its name pills and icon badges whole", async () => {
      const line = await page.evaluate(() => {
        (window as unknown as { show(c: number, w: number, s: boolean, e: boolean): void }).show(2, 640, false, true);
        const sentence = document.querySelector<HTMLElement>("[data-testid=row] .cv-agent-activity__sentence")!;
        const box = sentence.getBoundingClientRect();
        const parts = [...sentence.querySelectorAll<HTMLElement>(".cv-agent-tag, .cv-sender-icon__badge")].map(
          (node) => {
            const rect = node.getBoundingClientRect();
            return { kind: node.className, left: rect.left, right: rect.right, top: rect.top, bottom: rect.bottom };
          },
        );
        const words = [...sentence.querySelectorAll<HTMLElement>(".cv-agent-tag")].map((chip) => {
          const pad = parseFloat(getComputedStyle(chip).paddingLeft);
          return chip.getBoundingClientRect().left + pad;
        });
        const icon = sentence.parentElement!.querySelector<HTMLElement>(".cv-agent-activity__icon")!;
        return {
          box: { left: box.left, right: box.right, top: box.top, bottom: box.bottom },
          parts,
          firstWords: words[0]! - icon.getBoundingClientRect().right,
        };
      });
      expect(line.parts.filter((part) => part.kind.includes("badge")).length).toBeGreaterThan(0);
      for (const part of line.parts) {
        expect(part.left).toBeGreaterThanOrEqual(line.box.left - 0.5);
        expect(part.right).toBeLessThanOrEqual(line.box.right + 0.5);
        expect(part.top).toBeGreaterThanOrEqual(line.box.top - 0.5);
        expect(part.bottom).toBeLessThanOrEqual(line.box.bottom + 0.5);
      }
      expect(Math.round(line.firstWords)).toBe(8);
    });

    // Lucas, 2026-11-28, on "5 subagents finished": its faces sat 9, 4 and 4px apart with the star of
    // each cut at its foot, and a click on one opened that subagent. Once they all finished the faces
    // are one 5px step apart (a 21px pitch from the icon column), whole, and open nothing.
    test("a finished crowd's faces are 5px apart, whole, and open nothing", async () => {
      const crowd = await page.evaluate(() => {
        (window as unknown as { show(c: number, w: number, s: boolean, e: boolean): void }).show(3, 640, false, true);
        const row = document.querySelector<HTMLElement>("[data-testid=row]")!;
        const faces = [...row.querySelectorAll<HTMLElement>(".cv-subagent-started__face")];
        const strip = row.querySelector<HTMLElement>(".cv-subagent-started__faces")!.getBoundingClientRect();
        const badges = [...row.querySelectorAll<HTMLElement>(".cv-subagent-started__faces .cv-sender-icon__badge")];
        return {
          tags: faces.map((face) => face.tagName),
          lefts: faces.map((face) => face.getBoundingClientRect().left),
          badgesInside: badges.every((badge) => {
            const rect = badge.getBoundingClientRect();
            return rect.right <= strip.right + 0.5 && rect.bottom <= strip.bottom + 0.5 && rect.top >= strip.top - 0.5;
          }),
          badges: badges.length,
        };
      });
      expect(crowd.tags).toEqual(["SPAN", "SPAN", "SPAN"]);
      expect(crowd.lefts.slice(1).map((left, index) => Math.round(left - crowd.lefts[index]!))).toEqual([21, 21]);
      expect(crowd.badges).toBe(2);
      expect(crowd.badgesInside).toBe(true);
    });

    test("a chip drawn under a resting pointer is not lit until the pointer moves on it", async () => {
      await chips(1, 640);
      const box = (await page.locator(".cv-subagent-started__name").first().boundingBox())!;
      await chips(0, 640);
      await page.mouse.move(box.x + box.width / 2, box.y + box.height / 2);
      await chips(1, 640);
      const chip = page.locator(".cv-subagent-started__name").first();
      await expect(chip.evaluate((node) => getComputedStyle(node).boxShadow)).resolves.toBe("none");
      await page.mouse.move(box.x + box.width / 2 + 3, box.y + box.height / 2);
      await page.waitForFunction(
        () => getComputedStyle(document.querySelector(".cv-subagent-started__name")!).boxShadow !== "none",
        undefined,
        { timeout: 2_000 },
      );
    });
  });
});
