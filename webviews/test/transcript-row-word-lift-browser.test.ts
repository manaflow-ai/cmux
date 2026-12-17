// l10n-allow-file: browser fixture selectors and diagnostics, not shipped UI.
// cmux-web-test-timeout: 600
//
// Every transcript line that opens something lights its words all the way through under the
// pointer, as a tool row's ("Ran 2 commands") do: its words go from their rest tone to the
// transcript's text tone, its glyph stays, and nothing moves. Leo, 2026-11-09, on "Scheduled check"
// lighting only its chevron: "this scheduled check thing isn't highlighted all the way through like
// other tool calls are". So every row kind is swept, not only that one: background turns
// ("Scheduled check", "Background update", "4 background tasks finished", a reaction's line),
// "Report from …", a sub-session's line, a notice, "Background command
// completed", "Received N messages", the plan's summary and "Worked for". A line with nothing behind
// it (a compaction's note) never lights, nor does a "Subagent finished" line with no report: only its
// name chip opens the subagent and lights (Leo, 2026-11-05: "subagents need to have their clickable
// bit be highlighted instead of the whole line click sending me to the subagent righ split"). Measured in the page from the real transcript, gallery
// entries named below. design/chat-transcript.md.
//
// Since #53268 a turn's quiet background lines ("Scheduled check", "N background tasks finished") fold into that
// turn's "Worked for" and draw no line of their own, so they are swept as hidden (HIDDEN), not lit; a line that sits
// inside a closed "Worked for" is read with it opened. Default picked by Chief, 2026-12-03; a design-propose PR may change it.
//
// Real Chromium from Playwright; CI fails the file when it cannot launch (requireBrowserLane).
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, type Browser, type Page } from "playwright";
import { galleryFrame, warmGalleryFrame } from "./support/galleryFrame";
import { focusByKey } from "./support/focusByKey";
import { requireBrowserLane } from "./support/requireBrowserLane";

type Kind = {
  /** What the row is, in the report. */
  name: string;
  entry: string;
  /** The entry's variant, when the line is not in its first one. */
  variant?: string;
  /** The line the pointer visits. */
  line: string;
  /** The line's words, inside `line`. */
  words: string;
  /** The line's glyph, inside `line`, when it has one in the tool rows' icon column. */
  glyph?: string;
  /** False for a line with nothing behind it: it never lights. */
  lights?: boolean;
};

await requireBrowserLane("transcript-row-word-lift-browser.test.ts", async () => {
  const KINDS: Kind[] = [
    // The reference: a tool run's summary line.
    {
      name: "tool run (Ran 2 commands)",
      entry: "agent-pane.transcript-system-rows",
      line: "button.cv-tool.is-run",
      words: ".cv-tool__text",
      glyph: ".cv-tool__icon",
    },
    {
      name: "tool call (a command)",
      entry: "agent-pane.transcript-system-rows",
      line: "button.cv-tool.cv-command.is-toggle",
      words: ".cv-tool__text, .cv-command__text",
      glyph: ".cv-tool__icon",
    },
    {
      name: "Background update",
      entry: "agent-pane.lone-system-rows",
      line: "button.cv-background-turn",
      words: ".cv-agent-activity__sentence",
      glyph: ".cv-agent-activity__icon",
    },
    {
      // A failure's line under the default background-turn-look (inline): its rows already draw under
      // it, and since #48648 the line opens to the task that ran ("background tasks not expandable ...
      // why shouldn't they get the same treatment?", Leo, 2026-11-21): a button, lit as a tool row is.
      name: "background reaction line (opens its task)",
      entry: "agent-pane.background-reactions",
      line: 'button.cv-background-turn[data-opens="task"]',
      words: ".cv-agent-activity__sentence",
      glyph: ".cv-agent-activity__icon",
    },
    {
      name: "Subagent finished, no report (only its name chip opens)",
      entry: "agent-pane.background-tasks",
      line: "div.cv-subagent-done",
      words: ".cv-agent-activity__sentence",
      glyph: ".cv-tool__icon",
      lights: false,
    },
    {
      name: "Report from (subagent report)",
      entry: "agent-pane.subagent-report",
      line: "button.cv-subagent-report__head",
      words: ".cv-subagent-report__sentence",
    },
    {
      name: "sub-session line (its name chip opens its chat)",
      entry: "agent-pane.long-report",
      // A running stretch draws no finished call (live-turn-work `line`, shipped since 8a37e5fcf650).
      // In this variant the stretch that started the sub-session ended and its play opens it, so the
      // line is in sight while the lead works on. The play leaves the pointer on the name chip; the
      // test moves it away before it reads the line at rest.
      variant: "lead-running-hover",
      line: ".cv-disclosure__open",
      words: ".cv-disclosure__label",
      glyph: ".cv-disclosure__icon",
    },
    {
      name: "notice",
      entry: "agent-pane.notice-row",
      line: ".cv-received > .cv-disclosure__line > button.cv-disclosure__toggle:not(.is-chevron)",
      words: ".cv-notice__lead",
    },
    {
      name: "Background task completion",
      entry: "agent-pane.lone-system-rows",
      variant: "background-task",
      line: "button.cv-tool.cv-bgtask.is-toggle",
      words: ".cv-tool__text",
      glyph: ".cv-tool__icon",
    },
    {
      name: "Received N messages",
      entry: "agent-pane.inbox-notice",
      variant: "three",
      line: "button.cv-lane-batch__toggle",
      words: ".cv-tool__text",
    },
    {
      name: "Worked for",
      entry: "agent-pane.approved-tool-row",
      line: "button.cv-worked",
      words: ".cv-worked__label",
    },
    {
      name: "compaction note (opens nothing)",
      entry: "agent-pane.transcript-system-rows",
      line: "div.cv-compaction",
      words: ".cv-tool__text",
      lights: false,
    },
  ];

  // Quiet background lines #53268 folds into the turn's "Worked for": none is drawn, closed or opened.
  const HIDDEN: { name: string; entry: string; variant?: string; line: string }[] = [
    { name: "Scheduled check", entry: "agent-pane.transcript-system-rows", line: "button.cv-background-turn" },
    { name: "N background tasks finished", entry: "agent-pane.background-runs", line: "button.cv-background-turn" },
  ];

  setDefaultTimeout(300_000);
  try {
    await (await chromium.launch({ headless: true })).close();
  } catch {
    describe.skip("transcript row word lift", () => test("browser", () => {}));
    return;
  }
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  let browser: Browser;
  beforeAll(async () => {
    vite = await createServer({
      configFile: path.join(webviews, "vite.config.gallery-dev.ts"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await vite.listen();
    browser = await chromium.launch({ headless: true });
    await warmGalleryFrame(vite, "agent-pane.transcript-system-rows", { browser });
  });
  afterAll(async () => {
    await browser?.close();
    await vite?.close();
  });

  const open = async (entry: string, variant?: string) => {
    const page = await browser.newPage({ viewport: { width: 760, height: 2400 } });
    await page.emulateMedia({ reducedMotion: "reduce" });
    const port = (vite!.httpServer!.address() as { port: number }).port;
    await page.goto(
      `http://127.0.0.1:${port}${galleryFrame(entry, { variant, width: 760, exp: "background-turn-look", arm: "line" })}`,
    );
    await page.waitForFunction(() => document.documentElement.dataset.galleryReady === "1", undefined, {
      timeout: 120_000,
    });
    await page.evaluate(() => document.fonts.ready);
    // Each state is read as it settles: no transition is mid-way when it is read.
    await page.addStyleTag({
      content: "*, *::before, *::after { transition: none !important; animation: none !important; }",
    });
    return page;
  };

  /** The transcript's text tone, resolved in the page. */
  const textTone = (page: Page) =>
    page.evaluate(() => {
      const host = document.querySelector(".acpmux-row") ?? document.body;
      const el = document.createElement("span");
      el.style.color = "var(--cv-text)";
      host.appendChild(el);
      const color = getComputedStyle(el).color;
      el.remove();
      return color;
    });

  /** The line's words' and glyph's colours and the line's box. */
  const read = (page: Page, kind: Kind) =>
    page.evaluate(
      ({ line, words, glyph }) => {
        const el = [...document.querySelectorAll<HTMLElement>(`.acpmux-row ${line}`)].find(
          (candidate) => candidate.getBoundingClientRect().width > 0,
        );
        if (!el) return undefined;
        const word = el.querySelector(words) ?? (el.matches(words) ? el : null);
        const mark = glyph ? el.querySelector(glyph) : null;
        const box = el.getBoundingClientRect();
        const wordBox = word?.getBoundingClientRect();
        return {
          words: word ? getComputedStyle(word).color : "(no words)",
          glyph: mark ? getComputedStyle(mark).color : "",
          box: `${box.x},${box.y},${box.width},${box.height}`,
          wordBox: wordBox ? `${wordBox.x},${wordBox.y},${wordBox.width},${wordBox.height}` : "",
          point: wordBox ? { x: wordBox.x + Math.min(8, wordBox.width / 2), y: wordBox.y + wordBox.height / 2 } : null,
        };
      },
      { line: kind.line, words: kind.words, glyph: kind.glyph ?? "" },
    );

  /** Opens every closed "Worked for" fold, until none is left (a fold may hold another). */
  const openWorked = async (page: Page) => {
    for (let pass = 0; pass < 4; pass++) {
      const opened = await page.evaluate(() => {
        const closed = [
          ...document.querySelectorAll<HTMLElement>('.acpmux-row button.cv-worked[aria-expanded="false"]'),
        ];
        for (const fold of closed) fold.click();
        return closed.length;
      });
      if (!opened) return;
      await page
        .waitForFunction(
          () => !document.querySelector('.acpmux-row button.cv-worked[aria-expanded="false"]'),
          undefined,
          { timeout: 10_000 },
        )
        .catch(() => {});
    }
  };

  for (const hidden of HIDDEN)
    test(`${hidden.name}: folds into its turn's Worked for and draws no line (#53268)`, async () => {
      const page = await open(hidden.entry, hidden.variant);
      try {
        const drawn = () =>
          page.evaluate(
            (line) =>
              [...document.querySelectorAll<HTMLElement>(`.acpmux-row ${line}`)].filter(
                (el) => el.getBoundingClientRect().width > 0,
              ).length,
            hidden.line,
          );
        expect(`${hidden.name} closed: ${await drawn()}`).toBe(`${hidden.name} closed: 0`);
        await openWorked(page);
        expect(`${hidden.name} opened: ${await drawn()}`).toBe(`${hidden.name} opened: 0`);
      } finally {
        await page.close();
      }
    });

  for (const kind of KINDS)
    test(`${kind.name}: ${kind.lights === false ? "never lights" : "its words light all the way through on hover, nothing moves"}`, async () => {
      const page = await open(kind.entry, kind.variant);
      try {
        await page.mouse.move(1, 1);
        let rest = await read(page, kind);
        if (!rest) {
          // The line sits inside a closed "Worked for" (#53268 folds a turn's background rows into it).
          await openWorked(page);
          await page.mouse.move(1, 1);
          rest = await read(page, kind);
        }
        expect(rest, `${kind.entry} draws no ${kind.line}`).toBeDefined();
        expect(rest!.point).not.toBeNull();
        await page.mouse.move(rest!.point!.x, rest!.point!.y);
        const hover = await read(page, kind);
        const text = await textTone(page);
        if (kind.lights === false) expect(hover!.words).toBe(rest!.words);
        else expect(`${kind.name}: ${hover!.words}`).toBe(`${kind.name}: ${text}`);
        // The glyph never lights, and the line and its words keep their geometry.
        expect(hover!.glyph).toBe(rest!.glyph);
        expect(hover!.box).toBe(rest!.box);
        expect(hover!.wordBox).toBe(rest!.wordBox);
      } finally {
        await page.close();
      }
    });

  test("Worked for: the disclosure stays surface-free while it is hovered, pressed, focused and open", async () => {
    const page = await open("agent-pane.approved-tool-row");
    const toggle = page.locator("button.cv-worked.is-toggle").first();
    try {
      const background = () =>
        page.evaluate(() => getComputedStyle(document.querySelector("button.cv-worked.is-toggle")!).backgroundColor);

      if ((await toggle.getAttribute("aria-expanded")) === "true") await toggle.click();
      await page.mouse.move(1, 1);
      expect(await toggle.getAttribute("aria-expanded")).toBe("false");
      expect(await background()).toBe("rgba(0, 0, 0, 0)");

      await toggle.hover();
      expect(await background()).toBe("rgba(0, 0, 0, 0)");

      const box = await toggle.boundingBox();
      expect(box).not.toBeNull();
      await page.mouse.move(box!.x + box!.width / 2, box!.y + box!.height / 2);
      await page.mouse.down();
      expect(await background()).toBe("rgba(0, 0, 0, 0)");
      await page.mouse.up();
      expect(await toggle.getAttribute("aria-expanded")).toBe("true");

      await focusByKey(page, toggle);
      expect(await toggle.getAttribute("aria-expanded")).toBe("true");
      expect(await toggle.evaluate((element) => element.matches(":focus-visible"))).toBe(true);
      expect(await background()).toBe("rgba(0, 0, 0, 0)");

      await page.keyboard.press("Enter");
      expect(await toggle.getAttribute("aria-expanded")).toBe("false");
      expect(await background()).toBe("rgba(0, 0, 0, 0)");
    } finally {
      await page.close();
    }
  });
});
