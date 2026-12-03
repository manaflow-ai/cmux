// cmux-web-test-timeout: 300
// Composer visual snapshots: the composer card in each state it draws, at each width the pane takes
// as the sidebar is dragged, read in real Chromium.
//
// Leo, 2026-12-01 (ask-73dfa6319d): "this weird dot thing in the composer hasnt been removed yet"
// and "i just wanna make sure it's responsive to when i resize the sidebar". #70377 stopped the
// composer status dot drawing; nothing failed when a dot came back, or when a width or an
// attachment broke the card. This file is that net:
//   - no state at any width draws a stray dot: a small round painted element (or ::before /
//     ::after) with no text in the composer, the class of thing the status dot was;
//   - the card fits the pane at every width, and nothing in it spills past its edge or overlaps
//     another control in its foot;
//   - the pane is resized live (the sidebar drag), down to 320 px and up to 1400 px, and back:
//     the card ends at the height and width it started with;
//   - attachments (2 and 5 images, in the strip and inline views) stay inside the card at every
//     width;
//   - a snapshot of what each state shows at each width (visible foot controls, attachment
//     tiles, dots) is committed in __snapshots__; a change to it is a reviewed `bun test -u`.
// CMUX_COMPOSER_SHOTS=DIR writes a PNG of the composer per state and width (the PR's pictures).
//
// The page is the pane's dev entry with the in-page mock transport, in Chromium; CI fails the file
// when it cannot launch (requireBrowserLane).
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import { mkdirSync } from "node:fs";
import path from "node:path";
import { chromium, type Browser, type Page } from "playwright";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";
import { COMPOSER_EDITOR } from "../src/agent-session/acpmux/composerSelectors";

type ImageWindow = Window & { __images?: File[] };

/** What one state shows at one width (font-independent: no text widths, no pixel positions). */
type Facts = {
  dots: string[];
  row: string[];
  foot: string[];
  tiles: number;
  spills: string[];
  overlaps: string[];
  fits: boolean;
  card: { width: number; height: number };
};

type State = { name: string; view?: "strip" | "inline"; draft?: string; images?: number; cap?: boolean };

await requireBrowserLane("composer-visual-snapshots.test.ts", async () => {
  /** Pane widths the sidebar drag passes through, narrowest the pane allows to a wide window. */
  const WIDTHS = [1400, 1000, 760, 560, 420, 320] as const;
  const START = 760;

  const STATES: State[] = [
    { name: "empty" },
    { name: "one-line draft", draft: "Which of these layouts reads better?" },
    { name: "capped draft", cap: true },
    { name: "strip, 2 images", view: "strip", draft: "Compare these", images: 2 },
    { name: "strip, 5 images", view: "strip", draft: "Compare these", images: 5 },
    { name: "strip, 5 images, capped draft", view: "strip", cap: true, images: 5 },
    { name: "inline, 2 images", view: "inline", draft: "Compare these", images: 2 },
  ];

  setDefaultTimeout(240_000);
  try {
    await (await chromium.launch({ headless: true, timeout: 30_000 })).close();
  } catch {
    if (process.env.GITHUB_ACTIONS === "true") throw new Error("composer-visual-snapshots: chromium did not launch");
    console.warn("composer-visual-snapshots: skipping (run `bunx playwright install chromium`)");
    describe.skip("composer visual snapshots", () => test("chromium", () => {}));
    return;
  }
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");
  const shots = process.env.CMUX_COMPOSER_SHOTS;
  if (shots) mkdirSync(shots, { recursive: true });
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  let browser: Browser | undefined;

  beforeAll(async () => {
    vite = await createServer({
      configFile: path.join(webviews, "vite.config.acpmux-pane.mjs"),
      server: { port: 0, host: "127.0.0.1", strictPort: false, watch: { ignored: () => true } },
      logLevel: "error",
    });
    await vite.listen();
    await warmViteServer(vite, "/");
    browser = await chromium.launch({ headless: true });
  });
  afterAll(async () => {
    await browser?.close();
    await vite?.close();
  });

  async function stage(): Promise<Page> {
    const page = await browser!.newPage({ viewport: { width: START, height: 800 } });
    await page.addInitScript(() => {
      Object.assign(window, {
        webkit: { messageHandlers: { agentSession: { postMessage: async () => ({ ok: true, value: null }) } } },
        cmuxAcpmuxActions: { ready: async () => ({ protocolVersion: 1, transport: "mock", newSession: true }) },
      });
    });
    const { port } = vite!.httpServer!.address() as { port: number };
    await page.goto(`http://127.0.0.1:${port}/`);
    await page.locator(".acpmux-composer-prompt").waitFor();
    await page.locator(COMPOSER_EDITOR).click();
    return page;
  }

  /// The attachment view, from the prompt's own right-click menu (composer-field-menu.test.ts).
  async function view(page: Page, want: "strip" | "inline") {
    const current = await page.locator(".acpmux-composer-box").getAttribute("data-attachment-view");
    if (current === want) return;
    await page.evaluate(() => {
      const field = document.querySelector(".acpmux-md")!;
      const box = field.getBoundingClientRect();
      field.dispatchEvent(
        new MouseEvent("contextmenu", {
          bubbles: true,
          cancelable: true,
          clientX: box.left + 40,
          clientY: box.top + 12,
        }),
      );
    });
    await page
      .locator(".ui-context-menu [role=menuitem], .ui-context-menu [role=menuitemcheckbox]", {
        hasText: want === "strip" ? "Attachments at Top" : "Attachments Inline",
      })
      .click();
    await page.waitForSelector(".ui-context-menu", { state: "detached" });
    await page.waitForFunction(
      (want) => document.querySelector(".acpmux-composer-box")?.getAttribute("data-attachment-view") === want,
      want,
    );
    await page.locator(COMPOSER_EDITOR).click();
  }

  /// Until the card's box has held for 20 frames, so a reading never sees a layout on its way.
  const settle = (page: Page) =>
    page.evaluate(
      () =>
        new Promise<void>((resolve) => {
          const card = document.querySelector(".acpmux-composer-box")!;
          let last = "";
          let still = 0;
          let frames = 0;
          const step = () => {
            const r = card.getBoundingClientRect();
            const now = `${r.width.toFixed(2)}x${r.height.toFixed(2)}`;
            still = now === last ? still + 1 : 0;
            last = now;
            frames += 1;
            if (still >= 20 || frames > 600) resolve();
            // raf-read: the card's box each frame until it holds.
            else requestAnimationFrame(step);
          };
          // raf-read: the same wait, from the next frame.
          requestAnimationFrame(step);
        }),
    );

  async function attach(page: Page, count: number) {
    await page.evaluate(async (count) => {
      const files: File[] = [];
      for (let index = 0; index < count; index += 1) {
        const canvas = document.createElement("canvas");
        canvas.width = 640;
        canvas.height = 400;
        const context = canvas.getContext("2d")!;
        context.fillStyle = `hsl(${index * 60} 40% 40%)`;
        context.fillRect(0, 0, 640, 400);
        const blob = await new Promise<Blob>((resolve) => canvas.toBlob((png) => resolve(png!), "image/png"));
        files.push(new File([blob], `shot-${index}.png`, { type: "image/png" }));
      }
      (window as ImageWindow).__images = files;
    }, count);
    await page.evaluate((prompt) => {
      const field = document.querySelector(prompt)!;
      for (const file of (window as ImageWindow).__images!) {
        const data = new DataTransfer();
        data.items.add(file);
        const paste = new ClipboardEvent("paste", { clipboardData: data, bubbles: true, cancelable: true });
        if (paste.clipboardData !== data) Object.defineProperty(paste, "clipboardData", { value: data });
        field.dispatchEvent(paste);
      }
    }, COMPOSER_EDITOR);
    await page.waitForFunction(
      (want) =>
        document.querySelectorAll(".acpmux-composer-box .acpmux-attachment, .acpmux-composer-box img").length >= want,
      count,
      { timeout: 20_000 },
    );
  }

  /** Runs in the page: what the composer shows now. */
  function read(): Facts {
    const card = document.querySelector<HTMLElement>(".acpmux-composer-box")!;
    const composer = (card.closest(".acpmux-composer") as HTMLElement | null) ?? card;
    const cardBox = card.getBoundingClientRect();
    const visible = (el: Element) => {
      const r = el.getBoundingClientRect();
      if (r.width < 0.5 || r.height < 0.5) return false;
      for (let node: Element | null = el; node; node = node.parentElement) {
        const s = getComputedStyle(node);
        if (s.display === "none" || s.visibility === "hidden" || Number(s.opacity) === 0) return false;
      }
      return true;
    };
    const name = (el: Element) =>
      el.getAttribute("aria-label") ??
      el.getAttribute("data-testid") ??
      (typeof el.className === "string" && el.className.trim()
        ? `.${el.className.trim().split(/\s+/)[0]}`
        : el.tagName);
    const painted = (s: CSSStyleDeclaration) => {
      const clear = (c: string) => c === "transparent" || /rgba?\([^)]*,\s*0\)$/.test(c) || /\/\s*0\)$/.test(c);
      return (
        !clear(s.backgroundColor) ||
        (s.backgroundImage !== "none" && s.backgroundImage !== "") ||
        (s.boxShadow !== "none" && s.boxShadow !== "") ||
        (parseFloat(s.borderTopWidth) > 0 && !clear(s.borderTopColor))
      );
    };
    // A dot: at most 14 px, about square, fully rounded, painted, with no text and no picture in it.
    const round = (s: CSSStyleDeclaration, w: number, h: number) => {
      const radius = parseFloat(s.borderTopLeftRadius);
      return (s.borderTopLeftRadius.endsWith("%") && radius >= 50) || radius >= Math.min(w, h) / 2 - 0.5;
    };
    const dots: string[] = [];
    for (const el of composer.querySelectorAll("*")) {
      if (!visible(el)) continue;
      const r = el.getBoundingClientRect();
      const s = getComputedStyle(el);
      if (
        r.width <= 14 &&
        r.height <= 14 &&
        Math.abs(r.width - r.height) <= 1 &&
        round(s, r.width, r.height) &&
        painted(s) &&
        !(el.textContent ?? "").trim() &&
        !el.querySelector("svg, img, canvas") &&
        el.tagName !== "svg" &&
        !el.closest("svg")
      )
        dots.push(name(el));
      for (const pseudo of ["::before", "::after"] as const) {
        const p = getComputedStyle(el, pseudo);
        if (p.content === "none" || p.content === "normal" || p.display === "none") continue;
        const w = parseFloat(p.width);
        const h = parseFloat(p.height);
        if (w > 0 && h > 0 && w <= 14 && h <= 14 && Math.abs(w - h) <= 1 && round(p, w, h) && painted(p))
          dots.push(`${name(el)}${pseudo}`);
      }
    }
    // The controls, outermost named ones in reading order: the card's own row (+, the mic, Send) and
    // the foot (the model group), which sits under the card unless the row is in the box.
    const outermost = (root: Element | null) =>
      root
        ? [...root.querySelectorAll<HTMLElement>("button, [role=button], [aria-label]")].filter(
            (el, index, all) => visible(el) && !all.some((other, j) => j !== index && other.contains(el)),
          )
        : [];
    const inner = outermost(card.querySelector(".acpmux-composer-inner"));
    const footRow = composer.querySelector(".acpmux-composer-foot");
    const footControls = outermost(footRow).filter((el) => !inner.includes(el));
    const controls = [...inner, ...footControls];
    const composerBox = composer.getBoundingClientRect();
    const spills: string[] = [];
    // The foot: inside the composer's width (a control past the card's side is what a narrow pane breaks).
    for (const el of footControls) {
      const r = el.getBoundingClientRect();
      const within = footRow && card.contains(footRow) ? cardBox : composerBox;
      if (r.left < within.left - 1 || r.right > within.right + 1) spills.push(name(el));
    }
    for (const el of [...inner, ...card.querySelectorAll(".acpmux-attachment")]) {
      if (!visible(el)) continue;
      // A tile in a strip that scrolls sideways may sit past the edge; its strip may not.
      if (el.classList.contains("acpmux-attachment")) {
        const scroller = el.closest(".acpmux-attachments") as HTMLElement | null;
        if (scroller && scroller.scrollWidth > scroller.clientWidth + 1) continue;
      }
      const r = el.getBoundingClientRect();
      if (
        r.left < cardBox.left - 1 ||
        r.right > cardBox.right + 1 ||
        r.top < cardBox.top - 1 ||
        r.bottom > cardBox.bottom + 1
      )
        spills.push(name(el));
    }
    const strip = card.querySelector(".acpmux-attachments");
    if (strip && visible(strip)) {
      const r = strip.getBoundingClientRect();
      if (r.left < cardBox.left - 1 || r.right > cardBox.right + 1) spills.push(".acpmux-attachments");
    }
    const overlaps: string[] = [];
    for (let i = 0; i < controls.length; i += 1)
      for (let j = i + 1; j < controls.length; j += 1) {
        const a = controls[i]!.getBoundingClientRect();
        const b = controls[j]!.getBoundingClientRect();
        const x = Math.min(a.right, b.right) - Math.max(a.left, b.left);
        const y = Math.min(a.bottom, b.bottom) - Math.max(a.top, b.top);
        if (x > 1 && y > 1) overlaps.push(`${name(controls[i]!)} / ${name(controls[j]!)}`);
      }
    const tiles = [...card.querySelectorAll(".acpmux-attachment")].filter(visible).length;
    return {
      dots,
      row: inner.map(name),
      foot: footControls.map(name),
      tiles,
      spills,
      overlaps,
      fits:
        cardBox.left >= -0.5 &&
        cardBox.right <= document.documentElement.clientWidth + 0.5 &&
        document.documentElement.scrollWidth <= document.documentElement.clientWidth + 1,
      card: { width: cardBox.width, height: cardBox.height },
    };
  }

  async function capDraft(page: Page) {
    const lines = Array.from({ length: 60 }, (_, line) => `line ${line} of a long draft`).join("\n");
    await page.keyboard.insertText(lines);
  }

  const snapshot: Record<string, Record<number, { row: string[]; foot: string[]; tiles: number; dots: string[] }>> = {};

  for (const state of STATES) {
    test(`${state.name}: no dot, fits and holds through a live resize`, async () => {
      const page = await stage();
      if (state.view) await view(page, state.view);
      if (state.cap) await capDraft(page);
      else if (state.draft) await page.keyboard.insertText(state.draft);
      if (state.images) await attach(page, state.images);
      await settle(page);
      const start = await page.evaluate(read);
      const seen: Record<number, { row: string[]; foot: string[]; tiles: number; dots: string[] }> = {};
      // The sidebar drag: the pane narrows step by step, then widens back.
      for (const width of [
        ...WIDTHS.filter((w) => w < START),
        ...[...WIDTHS].reverse().filter((w) => w > START),
        START,
      ]) {
        await page.setViewportSize({ width, height: 800 });
        await settle(page);
        const facts = await page.evaluate(read);
        const label = `${state.name} @${width}`;
        if (facts.dots.length || facts.spills.length || facts.overlaps.length || !facts.fits)
          console.log(`facts ${label}`, JSON.stringify(facts));
        expect({ label, dots: facts.dots }).toEqual({ label, dots: [] });
        expect({ label, spills: facts.spills }).toEqual({ label, spills: [] });
        expect({ label, overlaps: facts.overlaps }).toEqual({ label, overlaps: [] });
        expect({ label, fits: facts.fits }).toEqual({ label, fits: true });
        if (state.images) expect(facts.tiles).toBe(state.images);
        seen[width] = { row: facts.row, foot: facts.foot, tiles: facts.tiles, dots: facts.dots };
        if (shots && width !== START)
          await page
            .locator(".acpmux-composer")
            .first()
            .screenshot({ path: path.join(shots, `${state.name.replace(/[^a-z0-9]+/gi, "-")}-${width}.png`) });
      }
      // Back at the width it started at, the card is the size it was: a drag leaves nothing behind.
      const end = await page.evaluate(read);
      expect(Math.abs(end.card.width - start.card.width)).toBeLessThanOrEqual(0.5);
      expect(Math.abs(end.card.height - start.card.height)).toBeLessThanOrEqual(0.5);
      snapshot[state.name] = seen;
      await page.close();
    });
  }

  test("snapshot: what each state shows at each width", () => {
    expect(Object.keys(snapshot).length).toBe(STATES.length);
    expect(snapshot).toMatchSnapshot();
  });
});
