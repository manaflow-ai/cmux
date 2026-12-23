// In Metal only the App draws the transcript and says which link or chip its pointer is on (metalRows/AppHover.tsx): the page's own
// hover card comes up there, as and where it does for the page's own link. Each is hovered in the page first, with a real pointer
// in a real browser (browser/metal-ink.harness.tsx), then said by the App.
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, webkit, type Browser, type Page } from "playwright";
import type { InkSaid, MetalInkPage } from "./browser/metal-ink.harness";
import type { HoverAsk, HoverPlace } from "../src/agent-session/acpmux/metalRows/asked";
import { probeEngineOrSkip, requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

await requireBrowserLane("metal-hover.browser.test.ts", async () => {
  setDefaultTimeout(120_000);
  const SITE = "https://example.com/oaks";
  const PULL = "https://github.com/example-org/garden/pull/12";
  const MORE = "The rest of the paragraph goes on for long enough to take a second line under the first one. ".repeat(
    3,
  );
  /** 8 by 6, one green. */
  const DRAWN =
    "iVBORw0KGgoAAAANSUhEUgAAAAgAAAAGCAIAAABxZ0isAAAAEUlEQVR42mOw6QnAihgGUgIAXzc0gbfgIh0AAAAASUVORK5CYII=";
  const SAID: InkSaid[] = [
    `Read [how oaks drink](${SITE}) and [the plan](${PULL}). ${MORE}`,
    `Water the north bed is under way. ${MORE}`,
    "- Water the north bed\n- The shed",
    { message: "The shed is tidy." },
    { read: "/garden/plans/beds.md" },
    {
      call: [
        { title: "Draw the beds", kind: "other" },
        { content: [{ type: "content", content: { type: "image", mimeType: "image/png", data: DRAWN } }] },
      ],
    },
  ];
  /** What to hover, and what the App calls a press there. */
  const NAMES: [what: string, element: string, press: string, words: string][] = [
    ["a site's link", `a[href="${SITE}"]`, `link:${SITE}`, "example.com"],
    ["a pull request's", `a[href="${PULL}"]`, `link:${PULL}`, "#12"],
    ["a chat's name with more under it", "p .acpmux-started-chip", "session:chat-north-bed", "Water the north bed"],
    ["a chat's name on the last line", "li .acpmux-started-chip", "session:chat-north-bed", "Water the north bed"],
    ["a sender's name", ".cv-received__from--open", "sender", "shed-lane"],
    ["a file's name", ".cv-tool__file", "facts:0", "/garden/plans/beds.md"],
    ["a call's picture", ".cv-tool-visual", "pic", "Draw the beds"],
  ];

  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  beforeAll(async () => {
    vite = await createServer({
      root: webviews,
      configFile: path.join(webviews, "vite.config.ts"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await vite.listen();
    await warmViteServer(vite, "/test/browser/metal-ink.html");
  });
  afterAll(async () => {
    await vite?.close();
  });

  const inPage = <Out>(page: Page, run: (ink: MetalInkPage) => Out | Promise<Out>) =>
    page.evaluate(`(${run.toString()})(window.__metalInk)`) as Promise<Out>;
  const says = (page: Page, hover: HoverAsk | null) =>
    page.evaluate((hover) => (window as any).__metalInk.tell({ hover }), hover);
  const NOWHERE = { x: 880, y: 1_180 };

  async function open(browser: Browser): Promise<Page> {
    const page = await browser.newPage({ viewport: { width: 900, height: 1_400 } });
    const { port } = vite!.httpServer!.address() as { port: number };
    await page.goto(`http://127.0.0.1:${port}/test/browser/metal-ink.html`);
    await page.waitForFunction(() => "__metalInk" in window);
    await page.evaluate((said) => (window as any).__metalInk.show([], ...said), SAID);
    // The turns that read a file and drew, whose calls are folded.
    await inPage(page, async (ink) => {
      for (const { id } of ink.rows().filter(({ k }) => k === "head").slice(-2)) await ink.press(id);
    });
    await page.locator(".cv-tool__file").waitFor();
    await page.locator(".cv-tool-visual img").waitFor();
    await page.mouse.move(NOWHERE.x, NOWHERE.y);
    return page;
  }

  /** Where the page has `element`, as the App says where it has its own. */
  async function place(page: Page, element: string, name: string): Promise<HoverPlace> {
    const rows = await inPage(page, (ink) => ink.rows());
    const row = rows.find(({ k, facts, pictures }) =>
      name === "sender" ? k === "received" : name === "pic" ? pictures : facts && name === "facts:0",
    );
    const press = name === "pic" ? row!.pictures![0]!.press! : name;
    const at = await page
      .locator(element)
      .first()
      .evaluate((node) => {
        const { x, y, width, height, bottom } = node.getBoundingClientRect();
        const words = node.closest("p, li")?.getBoundingClientRect();
        return { from: [x, y, width, height] as const, foot: words?.bottom ?? bottom };
      });
    return { id: row?.id ?? "reply", key: `${press} here`, press, ...at };
  }
  const middle = ([x, y, w, h]: HoverPlace["from"]) => ({ x: x + w / 2, y: y + h / 2 });

  for (const [name, engine] of [
    ["chromium", chromium],
    ["webkit", webkit],
  ] as const) {
    if (!(await probeEngineOrSkip(`metal-hover.browser.test.ts (${name})`, name, engine))) continue;
    let browser: Browser;
    beforeAll(async () => {
      browser = await engine.launch({ headless: true });
    });
    afterAll(async () => {
      await browser?.close();
    });

    test(`${name}: the page's card of what the App's pointer is on is the one the page's own link has`, async () => {
      const page = await open(browser);
      const own: { place: HoverPlace; card: { box: number[]; words: string } }[] = [];
      for (const [, element, press, words] of NAMES) {
        const at = await place(page, element, press);
        const { x, y } = middle(at.from);
        await page.mouse.move(x, y);
        const card = await inPage(page, (ink) => ink.card());
        expect(card.words).toContain(words);
        own.push({ place: at, card });
        await page.mouse.move(NOWHERE.x, NOWHERE.y);
        await inPage(page, (ink) => ink.noCard());
      }
      await page.evaluate(() => void (document.documentElement.dataset.metalTranscript = "solo"));
      for (const [index, { place, card }] of own.entries()) {
        const [what] = NAMES[index]!;
        await says(page, { ...middle(place.from), on: place });
        const up = await inPage(page, (ink) => ink.card());
        expect(up.words, what).toBe(card.words);
        for (const [side, at] of up.box.entries())
          expect(Math.abs(at - card.box[side]!), `${what}: ${up.box.join()} for ${card.box.join()}`).toBeLessThan(0.5);
        expect((await inPage(page, (ink) => ink.hovering())).at(-1)).toBe(place.key);
        await says(page, NOWHERE);
        await inPage(page, (ink) => ink.noCard());
        expect((await inPage(page, (ink) => ink.hovering())).at(-1)).toBe(false);
      }
      await page.close();
    });

    test(`${name}: a card stays for a pointer on its way to it and in it, follows its link, and goes as the reader scrolls`, async () => {
      const page = await open(browser);
      const link = await place(page, `a[href="${SITE}"]`, `link:${SITE}`);
      await page.evaluate(() => void (document.documentElement.dataset.metalTranscript = "solo"));
      const on = { ...middle(link.from), on: link };
      await says(page, on);
      const { box } = await inPage(page, (ink) => ink.card());
      const [x, y, , h] = box as [number, number, number, number];
      const inCard = { x: x + 12, y: y + h / 2 };

      // Its line moved under a pointer that did not: a streaming answer over it.
      const lower: HoverPlace = {
        ...link,
        from: [link.from[0], link.from[1] + 40, link.from[2], link.from[3]],
        foot: link.foot + 40,
      };
      await says(page, { ...on, still: true, on: undefined, card: lower });
      await page.waitForFunction(
        (y) => Math.abs(document.querySelector(".ui-tooltip")!.getBoundingClientRect().y - y) < 0.5,
        y + 40,
      );
      await says(page, { ...on, still: true, on: link, card: link });
      await page.waitForFunction(
        (y) => Math.abs(document.querySelector(".ui-tooltip")!.getBoundingClientRect().y - y) < 0.5,
        y,
      );

      // Off the App's view, onto the card, and there for longer than a card is left up without a pointer.
      await says(page, { ...inCard, y: y - 1, card: link });
      await says(page, { ...inCard, card: link });
      await page.mouse.move(inCard.x, inCard.y);
      const kept = page.waitForFunction(() => !document.querySelector(".ui-tooltip"), undefined, { timeout: 600 });
      expect(
        await kept.then(
          () => "gone",
          () => "up",
        ),
      ).toBe("up");

      // The browser says the pointer left for nothing of the page's, and the App that it has it, back on the link.
      const leaves = () =>
        page.evaluate(({ x, y }) => {
          const init = { bubbles: true, clientX: x, clientY: y, pointerType: "mouse", relatedTarget: null };
          document.querySelector(".ui-tooltip")!.dispatchEvent(new PointerEvent("pointerout", init));
        }, inCard);
      await leaves();
      await says(page, { ...on, card: link });
      const held = page.waitForFunction(() => !document.querySelector(".ui-tooltip"), undefined, { timeout: 600 });
      expect(
        await held.then(
          () => "gone",
          () => "up",
        ),
      ).toBe("up");
      // To nothing at all: out of the window.
      await leaves();
      await inPage(page, (ink) => ink.noCard());

      await page.mouse.move(NOWHERE.x, NOWHERE.y);
      await says(page, NOWHERE);
      await says(page, on);
      await inPage(page, (ink) => ink.card());
      await says(page, null);
      await inPage(page, (ink) => ink.noCard());
      expect((await inPage(page, (ink) => ink.hovering())).at(-1)).toBe(false);
      await page.close();
    });
  }
});
