// "Needs your input" is one look everywhere: the question card's (Lucas, 2026-11-28). Every webview
// mark for a chat that waits on the user takes the muted ink, with the question card's own icon where
// it had a dot (needsYou/NeedsYouMark.tsx), never the theme's attention yellow (`--agent-warning`) or
// the accent. Before, the same state was yellow on one surface and grey on the question card. This
// loads the real stylesheets in Chromium, in the order the app imports them, and reads each mark's
// computed colour.
import { readFileSync } from "node:fs";
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, type Browser } from "playwright";
import { requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("needs-input-mark-color.test.ts", async () => {
  setDefaultTimeout(60_000);
  try {
    await (await chromium.launch({ headless: true })).close();
  } catch {
    console.warn("needs-input-mark-color: skipping (run `bunx playwright install chromium`)");
    describe.skip("needs input mark colour", () => test("chromium", () => {}));
    return;
  }
  const src = path.resolve(import.meta.dir, "../src/agent-session");
  const css = [
    "shared/styles.css",
    "acpmux/styles.css",
    "acpmux/summary/summary.css",
    "acpmux/offer/suggestedTasks.css",
    "acpmux/started/startedSessions.css",
    // NeedsYou.tsx imports its sheet last, after the app's own.
    "acpmux/needsYou/needsYou.css",
  ]
    .map((file) => readFileSync(path.join(src, file), "utf8"))
    .join("\n");

  // Each surface that marks "needs your input", and which of its properties carries the mark. The
  // question card and its folded pill set the look: muted words with a grey question icon
  // (question/questionCard.css).
  const marks = [
    [
      "Needs your input jump pill",
      `<span class="acpmux-jump-latest acpmux-needs-you-pill"><svg class="acpmux-needs-you-mark"></svg></span>`,
      ".acpmux-needs-you-pill .acpmux-needs-you-mark",
      "color",
    ],
    [
      "Needs you header badge",
      `<span class="acpmux-needs-you-count"><svg class="acpmux-needs-you-mark"></svg></span>`,
      ".acpmux-needs-you-count .acpmux-needs-you-mark",
      "color",
    ],
    [
      "sidebar session mark",
      `<span class="acpmux-session-mark acpmux-session-mark-input"></span>`,
      ".acpmux-session-mark-input",
      "color",
    ],
    [
      "Chief dock status",
      `<span class="acpmux-chief-dock-status" data-status="attention"></span>`,
      ".acpmux-chief-dock-status",
      "color",
    ],
    [
      "floating chat status",
      `<span class="acpmux-floating-status" data-status="attention"></span>`,
      ".acpmux-floating-status",
      "background",
    ],
    ["home list dot", `<span class="acpmux-home-dot"></span>`, ".acpmux-home-dot", "background"],
    [
      "started chat status line",
      `<span class="acpmux-session-status" data-status="waiting"></span>`,
      ".acpmux-session-status",
      "color",
    ],
    [
      "summary agent state",
      `<span class="acpmux-summary-agent" data-status="waiting"><span class="acpmux-summary-agent__state"></span></span>`,
      ".acpmux-summary-agent__state",
      "color",
    ],
    [
      "suggested task dot",
      `<span class="acpmux-task-started" data-state="waiting"><span class="acpmux-task-dot"></span></span>`,
      ".acpmux-task-dot",
      "background",
    ],
  ] as const;

  // A grey accent and a blue one, each with a yellow attention colour the marks must not take.
  const themes = [
    { name: "grey accent", accent: "rgb(142, 142, 147)", warning: "rgb(255, 204, 0)" },
    { name: "blue accent", accent: "rgb(10, 132, 255)", warning: "rgb(230, 160, 20)" },
  ] as const;

  let browser: Browser | undefined;
  beforeAll(async () => {
    browser = await chromium.launch({ headless: true });
  });
  afterAll(async () => {
    await browser?.close();
  });

  for (const theme of themes) {
    test(`every needs-input mark is the muted ink, except on surfaces not moved yet: ${theme.name}`, async () => {
      const p = await browser!.newPage();
      const style = `--agent-accent:${theme.accent};--cmux-accent:${theme.accent};--agent-warning:${theme.warning};--agent-muted:rgb(120, 120, 120);--agent-danger:rgb(255, 59, 48)`;
      const body = marks.map(([name, html]) => `<div data-mark="${name}">${html}</div>`).join("");
      await p.setContent(`<style>${css}</style><div class="acpmux-shell" style="${style}">${body}</div>`);
      const looks = await p.evaluate(
        (list) =>
          list.map(([name, , selector, prop]) => {
            const el = document.querySelector<HTMLElement>(`[data-mark="${name}"] ${selector}`)!;
            const look = prop === "background" ? getComputedStyle(el).backgroundColor : getComputedStyle(el).color;
            return [name, look] as const;
          }),
        marks as unknown as [string, string, string, string][],
      );
      await p.close();
      // Surfaces not moved yet keep the attention colour (styles.css --acpmux-attention-mark); the
      // pill, the badge and the status lines are the muted ink.
      const attention = new Set([
        "Chief dock status",
        "suggested task dot",
        "sidebar session mark",
        "floating chat status",
        "home list dot",
      ]);
      expect(Object.fromEntries(looks)).toEqual(
        Object.fromEntries(marks.map(([name]) => [name, attention.has(name) ? theme.warning : "rgb(120, 120, 120)"])),
      );
    });
  }
});
