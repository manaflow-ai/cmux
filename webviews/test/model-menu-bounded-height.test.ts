// cmux-web-test-timeout: 300
// Lawrence: "model picker too tall". The model popup keeps to one default height and the available
// room: since #41212 (Lucas 2026-11-12: "we should have a default fixed height") that height is
// measured to fit six effort levels and Fast (`data-fit-height`), not a flat 259px.
// Its rail, model list and effort levels scroll independently while search and update stay in view.
// The account avatar opens a card: its active account heads it, and its other accounts scroll
// to the real last row without running past the window or reserving an empty spacer.
// Real Chromium and WebKit (the app's engine) on the gallery stage at a short window. CI fails the
// file when it cannot launch them (probeEngineOrSkip); elsewhere an engine that cannot launch skips. Locally:
// CMUX_BROWSER_TESTS=1 bun test test/model-menu-bounded-height.test.ts
// CMUX_MODEL_MENU_SHOTS=DIR also saves each case's PNG there.
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import { mkdirSync } from "node:fs";
import path from "node:path";
import { chromium, webkit, type Browser, type BrowserType, type Page } from "playwright";
import { galleryFrame, warmGalleryFrame } from "./support/galleryFrame";
import { installPaintedFrames } from "./support/paintedFrames";
import { probeEngineOrSkip, requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("model-menu-bounded-height.test.ts", async () => {
  setDefaultTimeout(240_000);
  const engines: [string, BrowserType][] = [];
  for (const engine of [
    ["chromium", chromium],
    ["webkit", webkit],
  ] as [string, BrowserType][])
    if (await probeEngineOrSkip("model-menu-bounded-height.test.ts", engine[0], engine[1])) engines.push(engine);
  if (engines.length === 0) return;

  const ENTRY = "agent-pane.model-picker";
  const MANY = "quick-menu-many-profiles";
  const FEW = "started-chat-accounts";
  const VIEWPORT = { width: 760, height: 360 };
  const SHOTS = process.env.CMUX_MODEL_MENU_SHOTS;
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  const browsers = new Map<string, Browser>();
  const stageURL = (variant: string, height: number) =>
    `http://127.0.0.1:${(vite!.httpServer!.address() as { port: number }).port}${galleryFrame(ENTRY, { variant, frame: "component", width: "normal", height, theme: "Apple System Colors" })}`;

  beforeAll(async () => {
    if (SHOTS) mkdirSync(SHOTS, { recursive: true });
    vite = await createServer({
      configFile: path.join(webviews, "vite.config.gallery-dev.ts"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await vite.listen();
    for (const [name, engine] of engines) browsers.set(name, await engine.launch({ headless: true }));
    await warmGalleryFrame(vite, ENTRY, { browser: [...browsers.values()][0], params: { variant: MANY } });
  });
  afterAll(async () => {
    for (const browser of browsers.values()) await browser.close();
    await vite?.close();
  });

  /** Lets running transitions finish, then two painted frames. */
  const atRest = (page: Page) =>
    page.evaluate(async () => {
      const finite = () =>
        document
          .getAnimations()
          .filter(
            (animation) =>
              animation.playState === "running" && Number.isFinite(animation.effect?.getComputedTiming().endTime),
          );
      for (let moving = finite(); moving.length > 0; moving = finite())
        await Promise.allSettled(moving.map((animation) => animation.finished));
      await window.cmuxPaintFrame();
      await window.cmuxPaintFrame();
    });

  /** The columns and their account card, after the gallery play opens both. */
  const open = async (
    engine: string,
    variant: string,
    availableHeight?: string,
    height = VIEWPORT.height,
  ): Promise<Page> => {
    const page = await browsers.get(engine)!.newPage({ viewport: { ...VIEWPORT, height } });
    await page.goto(stageURL(variant, height));
    await page.waitForFunction(() => document.documentElement.dataset.galleryReady, undefined, {
      timeout: 120_000,
    });
    expect(await page.evaluate(() => document.documentElement.dataset.galleryReady), "the gallery mounted").toBe("1");
    expect(
      await page.evaluate(() => window.cmuxGalleryPlayReport?.error),
      "the gallery play completed without a setup error",
    ).toBeUndefined();
    await page.locator(".acpmux-cols-card [role=button]").first().waitFor();
    await installPaintedFrames(page);
    if (availableHeight)
      await page.addStyleTag({
        content: `.ui-positioner:has(.acpmux-cols) { --available-height: ${availableHeight} !important; }`,
      });
    await atRest(page);
    return page;
  };

  type Box = { top: number; bottom: number; height: number };

  /** Read the fixed parts, then scroll each column and the account list to its real last row. */
  const measure = (page: Page) =>
    page.evaluate(() => {
      const box = (element: Element): Box => {
        const rect = element.getBoundingClientRect();
        return { top: rect.top, bottom: rect.bottom, height: rect.height };
      };
      const inside = (child: Box, parent: Box) => child.top >= parent.top - 0.5 && child.bottom <= parent.bottom + 0.5;
      const inWindow = (child: Box) => inside(child, { top: 0, bottom: innerHeight, height: innerHeight });
      const popup = document.querySelector<HTMLElement>(".acpmux-cols")!;
      const frame = popup.querySelector<HTMLElement>(".acpmux-cols-frame")!;
      const body = frame.querySelector<HTMLElement>(".acpmux-cols-body")!;
      const search = frame.querySelector<HTMLElement>(".acpmux-cols-search")!;
      const footer = frame.querySelector<HTMLElement>(".acpmux-cols-update");
      // Its own popover beside the menu (cmux#66084), not inside it.
      const card = document.querySelector<HTMLElement>(".acpmux-cols-card")!;
      // The card never grows the menu (#63167 follow-up): past the room the lists leave it, it
      // scrolls as one block. Scrolled to its end, its last child shows.
      const cardScrolls = card.scrollHeight > card.clientHeight + 1;
      card.scrollTop = card.scrollHeight;
      // The accounts, not the Harness section above them (a group of its own since #72133).
      const accountList = card.querySelector<HTMLElement>(
        ".acpmux-cols-card-list:not([role=group]):has(> .acpmux-cols-caption)",
      )!;
      const accounts = [...accountList.querySelectorAll<HTMLElement>("[role=button]")];
      const names = accounts.map((row) => row.querySelector(".acpmux-cols-name")?.textContent ?? "");
      const scrollEnd = (list: HTMLElement, rows: HTMLElement[]) => {
        list.scrollTop = list.scrollHeight;
        const last = rows.at(-1)!;
        return {
          rows: rows.length,
          scrolls: list.scrollHeight > list.clientHeight + 1,
          lastRow: last.textContent ?? "",
          // Scrolled to its end, the last row is whole inside its list. A list shorter than one row
          // (the effort levels between Reasoning and the pinned Fast in a 120px room, #41212) shows
          // as much of it as it can: the row's end on the list's end.
          lastRowShown:
            inWindow(box(last)) &&
            (inside(box(last), box(list)) ||
              (list.clientHeight < box(last).height &&
                list.scrollTop >= list.scrollHeight - list.clientHeight - 1 &&
                Math.abs(
                  box(last).bottom - (box(list).bottom - Number.parseFloat(getComputedStyle(list).paddingBottom)),
                ) <= 1)),
          where: `row ${JSON.stringify(box(last))} in list ${JSON.stringify(box(list))} scrollTop ${list.scrollTop}/${list.scrollHeight - list.clientHeight}`,
        };
      };
      const frameBox = box(frame);
      const cardChildren = [...card.children].map(box).filter((child) => child.height > 0);
      return {
        windowHeight: innerHeight,
        popup: box(popup),
        frame: frameBox,
        available: Number.parseFloat(
          getComputedStyle(popup.closest(".ui-positioner")!).getPropertyValue("--available-height"),
        ),
        childClipped: [...frame.children].some((child) => !inside(box(child), frameBox)),
        search: inside(box(search), frameBox),
        footerPresent: !!footer,
        footer: !footer || inside(box(footer), frameBox),
        fitHeight: Number(frame.dataset.fitHeight),
        // The rail and the models (.acpmux-cols-lists), and the effort column's levels, which scroll
        // between its Reasoning heading and Fast (.acpmux-cols-tune-scroll, #41212).
        columns: [
          ...body.querySelectorAll<HTMLElement>(":scope > .acpmux-cols-lists > .acpmux-cols-list"),
          ...body.querySelectorAll<HTMLElement>(":scope > .acpmux-cols-tune > .acpmux-cols-tune-scroll"),
        ].map((list) => ({
          ...scrollEnd(list, [...list.querySelectorAll<HTMLElement>("[role]")]),
          box: box(list),
          overflow: getComputedStyle(list).overflowY,
          inside: inside(box(list), frameBox),
        })),
        account: {
          box: box(card),
          cardScrolls,
          contentBottom: Math.max(...cardChildren.map((child) => child.bottom)),
          current: card.querySelector(".acpmux-cols-card-name")?.textContent ?? "",
          listHeight: box(accountList).height,
          contentHeight:
            [...accountList.children].reduce((height, child) => height + box(child).height, 0) +
            Number.parseFloat(getComputedStyle(accountList).paddingTop) +
            Number.parseFloat(getComputedStyle(accountList).paddingBottom),
          names,
          ...scrollEnd(accountList, accounts),
        },
      };
    });

  const expectBounded = (layout: Awaited<ReturnType<typeof measure>>) => {
    expect(Number.isFinite(layout.fitHeight), "the menu measured its default height").toBe(true);
    expect(layout.frame.height, "the columns keep their default height").toBeLessThanOrEqual(layout.fitHeight + 0.5);
    if (Number.isFinite(layout.available))
      expect(layout.frame.height, "the columns fit their published room").toBeLessThanOrEqual(layout.available + 0.5);
    expect(layout.popup.top, "the popup starts inside the window").toBeGreaterThanOrEqual(-0.5);
    expect(layout.popup.bottom, "the popup ends inside the window").toBeLessThanOrEqual(layout.windowHeight + 0.5);
    expect(layout.childClipped, "none of the frame's fixed parts are clipped").toBe(false);
    expect(layout.search, "search stays visible above the scrolling columns").toBe(true);
    expect(layout.footer, "the update stays visible below the scrolling columns").toBe(true);
    expect(layout.columns, "rail, models and settings scroll independently").toHaveLength(3);
    for (const column of layout.columns) {
      expect(column.overflow).toMatch(/auto|scroll/);
      expect(column.inside, "the column is inside the frame").toBe(true);
      expect(column.rows, "the fixture exercises each column").toBeGreaterThan(0);
      expect(column.lastRowShown, `the column scrolls to its last row (${column.lastRow}): ${column.where}`).toBe(true);
    }
    expect(layout.account.box.top, "the card starts inside the window").toBeGreaterThanOrEqual(-0.5);
    expect(layout.account.box.bottom, "the card ends inside the window").toBeLessThanOrEqual(layout.windowHeight + 0.5);
    expect(layout.account.box.height, "the card keeps to the window's cap").toBeLessThanOrEqual(
      layout.windowHeight - 15.5,
    );
    expect(layout.account.listHeight, "the account list is no taller than its content").toBeLessThanOrEqual(
      layout.account.contentHeight + 1,
    );
    expect(layout.account.box.bottom, "no empty space below the card's content").toBeLessThanOrEqual(
      layout.account.contentBottom + 1,
    );
    expect(layout.account.lastRowShown, "the last account is fully visible after scrolling").toBe(true);
  };

  /** The page as it stands (opened, or each list scrolled to its end), into CMUX_MODEL_MENU_SHOTS. */
  const shoot = async (page: Page, name: string) => {
    if (SHOTS) await page.screenshot({ path: path.join(SHOTS, `${name}.png`) });
  };

  for (const [engine] of engines) {
    for (const [label, override] of [
      ["the room Base UI publishes", undefined],
      ["a smaller published room", "120px"],
    ] as const) {
      test(`${engine}, ${label}: 48 profiles keep to the short window and scroll to the last one`, async () => {
        const page = await open(engine, MANY, override);
        const shot = `${engine}-${MANY}-${override ?? "published"}`;
        await shoot(page, `${shot}-open`);
        const layout = await measure(page);
        console.log(`::notice title=model-menu-bounded-height (${engine} ${label})::${JSON.stringify(layout)}`);
        await shoot(page, `${shot}-end`);
        if (override === undefined)
          expect(Number.isFinite(layout.available), "Base UI publishes a finite available height").toBe(true);
        // The active account heads the card; only the other 47 accounts are switching rows.
        expect(layout.account.current).toBe("Claude account 1");
        expect(layout.account.names.filter((name) => name.startsWith("Claude account "))).toHaveLength(47);
        expect(layout.account.lastRow).toContain("Claude account 48");
        // The card scrolls as one block (#65826), never the list inside it.
        expect(layout.account.cardScrolls, "the long account list scrolls inside the card").toBe(true);
        expect(layout.footerPresent, "the update footer is present").toBe(true);
        expectBounded(layout);
        await page.close();
      });
    }

    test(`${engine}: a short account card is as tall as its content, or scrolls to it in the menu's own height`, async () => {
      // Leave room for the card's avatar header as well as its few switching rows.
      const page = await open(engine, FEW, undefined, 520);
      await shoot(page, `${engine}-${FEW}-open`);
      const layout = await measure(page);
      console.log(`::notice title=model-menu-bounded-height (${engine} short list)::${JSON.stringify(layout)}`);
      expect(layout.account.names).toContain("Anthropic API key");
      expect(layout.account.names.length).toBeGreaterThan(1);
      expect(layout.account.scrolls, "a short account list does not need to scroll").toBe(false);
      // Scrolled to its end (measure), the card's last child reaches its bottom whether or not the
      // card had to scroll in the menu's fixed height.
      expect(layout.account.box.bottom, "no room under the card's last child").toBeGreaterThanOrEqual(
        layout.account.contentBottom - 1,
      );
      console.log(`card scrolls in the menu's own height: ${layout.account.cardScrolls}`);
      expectBounded(layout);
      await page.close();
    });
  }
});
