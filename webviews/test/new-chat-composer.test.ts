// The new chat's composer is the chat's composer (Leo 2026-10-25: "what is going on with the composer
// area in the Command I section? Like, why is that a different style from everything else? It's just
// kind of strange."). Cmd-I's new chat drew the location strip as a tab joined to the card, which
// squared the card's top corners and drew one rim round both, and a sentence over it ("New chats in
// this workspace start in a private folder. Choose Folder…"). Now (agent-pane.new-chat-composer):
//   - the new chat's card is the started chat's: the same component, the same four corners and the
//     same rim, Claude's look and Codex's;
//   - the folder and computer chips stand over the card, apart from it;
//   - no private-folder sentence stands over the composer: the folder chip's menu says it, and its
//     Choose folder… asks the host's workspace folder sheet (`workspace.chooseFolder`), as the
//     sentence's link did;
//   - the folder and computer are the location strip's chips, as the New Tab's composer draws them:
//     the same controls and the same size (Claude's New Tab draws them in its quiet row under the
//     box, #24519);
//   - the first send still carries the prompt and a pasted attachment.
//
// Real Chromium from Playwright; CI fails the file when it cannot launch (requireBrowserLane).
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, type Browser, type Page } from "playwright";
import { galleryFrame, warmGalleryFrame } from "./support/galleryFrame";
import { playFailures } from "./support/galleryPlay";
import { requireBrowserLane } from "./support/requireBrowserLane";

type Card = {
  look: string | null;
  component: string | null;
  /// The strip and the card are the Composer's own children, the card the one ComposerBox draws.
  nested: boolean;
  radii: string[];
  ring: string;
  strip: { bottom: number } | null;
  top: number;
  sentence: boolean;
};

await requireBrowserLane("new-chat-composer.test.ts", async () => {
  const ENTRY = "agent-pane.new-chat-composer";
  setDefaultTimeout(180_000);
  try {
    await (await chromium.launch({ headless: true })).close();
  } catch {
    console.warn("new-chat-composer: skipping (run `bunx playwright install chromium`)");
    describe.skip("new chat composer", () => test("chromium", () => {}));
    return;
  }

  const webviews = path.resolve(import.meta.dir, "..");
  const { createServer } = await import("vite");
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  let browser: Browser | undefined;

  const stageURL = (variant: string) =>
    `http://127.0.0.1:${(vite!.httpServer!.address() as { port: number }).port}${galleryFrame(ENTRY, { variant })}`;

  beforeAll(async () => {
    vite = await createServer({
      configFile: path.join(webviews, "vite.config.gallery-dev.ts"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await vite.listen();
    browser = await chromium.launch({ headless: true });
    await warmGalleryFrame(vite, ENTRY, { browser, params: { variant: "claude" } });
    await warmGalleryFrame(vite, "agent-pane.new-tab", { browser, params: { variant: "minimal-default" } });
  });
  afterAll(async () => {
    await browser?.close();
    await vite?.close();
  });

  const open = async (variant: string): Promise<Page> => {
    const page = await browser!.newPage({ viewport: { width: 720, height: 640 } });
    await page.goto(stageURL(variant));
    await page.waitForFunction(
      () => {
        const ready = document.documentElement.dataset.galleryReady;
        return ready === "1" || ready === "error";
      },
      undefined,
      { timeout: 90_000 },
    );
    await page.locator(".acpmux-composer-box").waitFor();
    return page;
  };

  /** Runs in the page: the composer's card, the strip over it and any sentence over the composer. */
  function measure(): Card {
    // The prompt's focus tone is no part of the card's look: measure both cards at rest.
    (document.activeElement as HTMLElement | null)?.blur();
    const box = document.querySelector<HTMLElement>(".acpmux-composer-box")!;
    const style = getComputedStyle(box);
    const strip = document.querySelector(".acpmux-composer-strip")?.getBoundingClientRect();
    const form = box.closest("form");
    return {
      look: form?.getAttribute("data-composer-look") ?? null,
      component: form?.getAttribute("data-cmux-component") ?? null,
      nested:
        box.parentElement === form &&
        box.classList.contains("ui-glass") &&
        (document.querySelector(".acpmux-composer-strip")?.parentElement ?? form) === form,
      radii: [
        style.borderTopLeftRadius,
        style.borderTopRightRadius,
        style.borderBottomRightRadius,
        style.borderBottomLeftRadius,
      ],
      // The card's own rim: a strip joined to it moved the rim onto a layer over both.
      ring: style.boxShadow,
      strip: strip ? { bottom: strip.bottom } : null,
      top: box.getBoundingClientRect().top,
      sentence: document.querySelector(".acpmux-folder-choice") !== null,
    };
  }

  const card = async (variant: string): Promise<Card> => {
    const page = await open(variant);
    const measured = await page.evaluate(measure);
    await page.close();
    return measured;
  };

  for (const variant of ["claude", "project", "remote"])
    test(`${variant}: the new chat's card is the started chat's card`, async () => {
      const started = await card("started");
      const fresh = await card(variant);
      expect(fresh.component).toBe("Composer");
      expect(started.component).toBe("Composer");
      expect(fresh.nested).toBe(true);
      expect(fresh.radii).toEqual(started.radii);
      expect(fresh.radii.every((radius) => parseFloat(radius) > 0)).toBe(true);
      expect(fresh.ring).toBe(started.ring);
      expect(fresh.strip).not.toBeNull();
      expect(fresh.look).toBeNull();
      expect(fresh.top - fresh.strip!.bottom).toBeGreaterThanOrEqual(2);
      expect(fresh.top - fresh.strip!.bottom).toBeLessThanOrEqual(10);
    });

  test("the reported remote chat shows its folder and machine on the first composer strip", async () => {
    const page = await browser!.newPage({ viewport: { width: 720, height: 640 } });
    await page.addInitScript(() => {
      const observer = new MutationObserver(() => {
        const strip = document.querySelector(".acpmux-composer-strip");
        if (!strip?.querySelector(".acpmux-location-button")) return;
        document.documentElement.dataset.firstComposerPlace = strip.textContent ?? "";
        observer.disconnect();
      });
      observer.observe(document, { childList: true, subtree: true });
    });
    await page.goto(stageURL("remote"));
    await page.waitForFunction(() => document.documentElement.dataset.firstComposerPlace !== undefined);
    const place = await page.evaluate(() => document.documentElement.dataset.firstComposerPlace);
    await page.close();
    expect(place).toContain("relay");
    expect(place).toContain("studio-mac");
  });

  // Codex's look keeps its tray (composerLook.css); the card over it is the started Codex chat's.
  test("codex: the card keeps its four corners and its rim over the tray", async () => {
    const started = await card("started-codex");
    const fresh = await card("codex");
    expect(fresh.look).toBe("codex");
    expect(fresh.strip).not.toBeNull();
    expect(fresh.top - fresh.strip!.bottom).toBeCloseTo(-10, 1);
    expect(fresh.component).toBe("Composer");
    expect(fresh.nested).toBe(true);
    expect(fresh.radii).toEqual(started.radii);
    expect(fresh.ring).toBe(started.ring);
  });

  /** Runs in the page: where the composer stands in the pane, and any builder question over it. */
  function placement() {
    const main = document.querySelector<HTMLElement>(".acpmux-main")!;
    const pane = main.getBoundingClientRect();
    const form = document.querySelector(".acpmux-composer-box")!.closest("form")!.getBoundingClientRect();
    const hero = document.querySelector(".acpmux-empty-title")?.getBoundingClientRect();
    const stage = main.querySelector(":scope > .acpmux-stage")!.getBoundingClientRect();
    return {
      position: main.getAttribute("data-empty-chat-composer"),
      /// The composer's middle, from the pane's middle, as a share of the pane's height.
      offset: (form.top + form.height / 2 - (pane.top + pane.height / 2)) / pane.height,
      below: pane.bottom - form.bottom,
      /// The builder question's distance from the stage's foot; null on the plain new chat.
      heroAbove: hero ? stage.bottom - hero.bottom : null,
    };
  }

  // Settings' Empty Chat Message Box (agentPane.emptyChatComposerPosition): Bottom, the default,
  // docks the composer as before; Center sits it in the pane's middle.
  test("an empty chat's composer docks at the bottom by default", async () => {
    const page = await open("claude");
    const at = await page.evaluate(placement);
    await page.close();
    expect(at.position).toBeNull();
    expect(at.below).toBeLessThan(40);
    expect(at.offset).toBeGreaterThan(0.25);
  });

  for (const variant of ["centered", "centered-codex"])
    test(`${variant}: Center sits the empty chat's composer in the pane's middle`, async () => {
      const page = await open(variant);
      const at = await page.evaluate(placement);
      await page.close();
      expect(at.position).toBe("center");
      expect(Math.abs(at.offset)).toBeLessThan(0.12);
      expect(at.below).toBeGreaterThan(120);
      // The plain new chat: no "What should we build" question over the composer (EmptyState.tsx).
      expect(at.heroAbove).toBeNull();
    });

  /** Runs in the page: the strip's chips (folder, computer) and where they stand over `card`. */
  function chips(card: string) {
    const strip = document.querySelector(".acpmux-composer-strip")!;
    const box = document.querySelector(card)!.getBoundingClientRect();
    const buttons = [...strip.querySelectorAll<HTMLElement>(".acpmux-location-button")].slice(0, 2);
    return {
      labels: buttons.map((button) => button.getAttribute("aria-label")?.split(":")[0] ?? ""),
      heights: buttons.map((button) => button.getBoundingClientRect().height),
      fonts: buttons.map((button) => {
        const style = getComputedStyle(button);
        return `${style.fontSize} ${style.fontWeight} ${style.color}`;
      }),
      gap: box.top - strip.getBoundingClientRect().bottom,
      /// How far under the card the chips start (the quiet row's strip draws no box of its own).
      below: Math.min(...buttons.map((button) => button.getBoundingClientRect().top)) - box.bottom,
      footer: strip.closest(".nt-foot") !== null,
      filled: getComputedStyle(strip).backgroundColor !== "rgba(0, 0, 0, 0)",
    };
  }

  test("the folder and computer are the New Tab composer's chips", async () => {
    const page = await open("claude");
    const chat = await page.evaluate(chips, ".acpmux-composer-box");
    await page.close();
    const tab = await browser!.newPage({ viewport: { width: 720, height: 640 } });
    await tab.goto(
      `http://127.0.0.1:${(vite!.httpServer!.address() as { port: number }).port}${galleryFrame("agent-pane.composer-look", { variant: "newtab-claude" })}`,
    );
    await tab.waitForFunction(() => document.documentElement.dataset.galleryReady === "1", undefined, {
      timeout: 90_000,
    });
    await tab.evaluate(() => (document.activeElement as HTMLElement | null)?.blur());
    const newTab = await tab.evaluate(chips, ".nt-box");
    await tab.close();
    // The computer is "Computer", or "Environment" with preview features on: the same on both.
    expect(chat.labels[0]).toBe("Folder");
    expect(chat.labels).toHaveLength(2);
    expect(newTab.labels).toEqual(chat.labels);
    // Each surface's chips are one size and one type. The New Tab composer is one card with its own
    // chip spec since #57406 (0380bce741c, newtab/screen.css: 26 px chips, --uc-chip-h, 12.5 px text);
    // the chat's strip keeps --acpmux-location-height (22 px at density 1, #41207).
    expect(new Set(chat.heights).size).toBe(1);
    expect(new Set(newTab.heights).size).toBe(1);
    expect(chat.heights[0]).toBe(22);
    expect(newTab.heights[0]).toBe(26);
    expect(new Set(chat.fonts).size).toBe(1);
    expect(new Set(newTab.fonts).size).toBe(1);
    expect(chat.filled).toBe(false);
    expect(newTab.filled).toBe(false);
    // Both heads stand a few px over their card, the same gap (Leo 2026-10-29: "project and
    // cloudness at the top ... and stop making them take up so much space").
    expect(chat.gap).toBeGreaterThanOrEqual(2);
    expect(chat.gap).toBeLessThanOrEqual(10);
    expect(newTab.footer).toBe(false);
    expect(newTab.gap).toBe(chat.gap);
  });

  test("no private-folder sentence over the composer or under the folder chip's menu", async () => {
    expect((await card("claude")).sentence).toBe(false);
    const page = await open("folder-menu");
    const menu = await page.evaluate(() => {
      const popup = document.querySelector(".acpmux-location-menu");
      return {
        actions: [...(popup?.querySelectorAll(".acpmux-location-action") ?? [])].map((row) => row.textContent?.trim()),
        privateFolder: popup?.textContent?.includes("private folder") ?? false,
        sentence: document.querySelector(".acpmux-folder-choice") !== null,
      };
    });
    await page.close();
    expect(menu).toEqual({ actions: ["Add project…"], privateFolder: false, sentence: false });
  });

  test("Folder on this Mac asks the host's workspace folder sheet", async () => {
    const page = await open("choose-folder");
    await page.waitForFunction(() => Boolean(document.documentElement.dataset.galleryPlay));
    const result = await page.evaluate(() => ({
      report: JSON.stringify((window as unknown as { cmuxGalleryPlayReport?: unknown }).cmuxGalleryPlayReport),
      calls: (window as unknown as { cmuxGalleryLog: { method: string }[] }).cmuxGalleryLog.map(({ method }) => method),
    }));
    await page.close();
    expect(playFailures(result.report)).toEqual([]);
    expect(result.calls).toContain("workspace.chooseFolder");
    expect(result.calls).not.toContain("project.browse");
  });

  test("a real pointer click on Folder on this Mac asks the workspace sheet once", async () => {
    const page = await open("folder-menu");
    await page.getByRole("option", { name: "Add project…", exact: true }).click();
    await page.getByRole("option", { name: /^Folder on this Mac/ }).click();
    await page.waitForFunction(() =>
      (window as unknown as { cmuxGalleryLog: { method: string }[] }).cmuxGalleryLog.some(
        ({ method }) => method === "workspace.chooseFolder",
      ),
    );
    const count = await page.evaluate(
      () =>
        (window as unknown as { cmuxGalleryLog: { method: string }[] }).cmuxGalleryLog.filter(
          ({ method }) => method === "workspace.chooseFolder",
        ).length,
    );
    await page.locator(".acpmux-location-menu").waitFor({ state: "hidden" });
    await page.close();
    expect(count).toBe(1);
  });

  test("the first send carries the prompt and the pasted attachment", async () => {
    const page = await open("first-send");
    await page.waitForFunction(() => Boolean(document.documentElement.dataset.galleryPlay), undefined, {
      timeout: 60_000,
    });
    const result = await page.evaluate(() => {
      const log = (window as unknown as { cmuxGalleryLog: { method: string; params?: { prompt?: unknown } }[] })
        .cmuxGalleryLog;
      return {
        report: JSON.stringify((window as unknown as { cmuxGalleryPlayReport?: unknown }).cmuxGalleryPlayReport),
        prompts: log
          .filter(({ method }) => method === "acpmux session/prompt")
          .map(({ params }) => JSON.stringify(params?.prompt)),
      };
    });
    await page.close();
    expect(playFailures(result.report)).toEqual([]);
    expect(result.prompts).toHaveLength(1);
    expect(result.prompts[0]).toContain("Why does the build fail?");
    expect(result.prompts[0]).toContain("[build] step 40: compiling module 40");
  });
});
