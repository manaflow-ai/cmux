// Feel check: the chat header's tools while the pane divider moves (headerOverflow.ts, ChatHeaderTools.tsx).
// Leo, 2026-11-29: "it just simply doesnt follow the divider when moving. why is it so slow? it shouldn't
// be so slow. and it's causing all manner of layout shifts. i feel like when things get small, its browser
// icon then terminal icon should gradually just shrink out of view, leaving only the session info, then
// leaving only hte ellipsis."
//
// The divider is the focused pane's right edge in the two-panes gallery: each frame sets that pane's
// width (slow, fast, in bursts, all the way in and back out), and the probe reads every painted frame.
// Verdicts (numbers, not screenshots):
// - the row's ••• keeps its rest gap from the divider on every frame (it follows, no lag);
// - the row never pokes out past the pane's left edge;
// - each tool leaves (and comes back) once on a one-way move: no back and forth;
// - Browser goes before Terminal, Terminal before Session Info, and ••• stays;
// - no layout shift is scored.
import { describe, setDefaultTimeout, test } from "bun:test";
import type { Page } from "playwright";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { frames, record } from "./feel/probe";
import { chromiumLaunches, expectPass, feelStage } from "./feel/stage";
import type { FeelTrace, ProbeSpec } from "./feel/trace";
import { flips } from "./feel/verdicts";

await requireBrowserLane("feel-header-fold.test.ts", async () => {
  setDefaultTimeout(120_000);
  if (!(await chromiumLaunches())) {
    describe.skip("feel: header fold", () => test("chromium", () => {}));
    return;
  }
  const PANE = 'section[data-gallery-pane="focused"]';
  const TOOLS = `${PANE} .acpmux-header-tools`;
  const SPEC: ProbeSpec = {
    boxes: {
      pane: PANE,
      tools: TOOLS,
      more: `${TOOLS} > :last-child`,
      browser: `${TOOLS} [data-quick-action="browser"]`,
      terminal: `${TOOLS} [data-quick-action="terminal"]`,
      panel: `${TOOLS} .acpmux-header-panel-toggle`,
    },
    states: {
      browser: { selector: `${TOOLS} [data-quick-action="browser"]:not([data-header-shrink])` },
      terminal: { selector: `${TOOLS} [data-quick-action="terminal"]:not([data-header-shrink])` },
      panel: { selector: `${TOOLS}:not([data-header-fold-panel]) .acpmux-header-panel-toggle` },
    },
  };

  const { scenario, testFor } = feelStage({
    entry: "agent-pane.header-tools",
    variant: "two-panes",
    component: "header-fold",
    viewport: { width: 860, height: 420 },
    prepare: async (page) => {
      page.on("pageerror", (error) => console.log(`[pageerror] ${error.stack ?? error.message}`));
      page.on("console", (m) => m.type() === "error" && console.log(`[console.error] ${m.text().slice(0, 800)}`));
      await page.waitForSelector(TOOLS);
    },
  });

  /** Moves the divider through `widths`, one width per painted frame (as a hand dragging it would). */
  const moveDivider = async (page: Page, widths: number[]) => {
    for (const width of widths) {
      // A dev-server reload mid-run (Vite re-optimizing a dependency) drops the pane for a moment:
      // wait for it to come back rather than fail the scenario on a missing element.
      if (!(await page.$(PANE))) {
        const body = await page.evaluate(() => document.body.innerText.slice(0, 1500));
        throw new Error(`the focused pane left the page at width ${width}: ${body}`);
      }
      await page.evaluate(
        ({ pane, width }) => {
          const el = document.querySelector<HTMLElement>(pane);
          if (el) el.style.flex = `0 0 ${width}px`;
        },
        { pane: PANE, width },
      );
      await frames(page, 1);
    }
  };

  const ramp = (from: number, to: number, perFrame: number) => {
    const out: number[] = [];
    const dir = Math.sign(to - from);
    for (let w = from; dir * (to - w) > 0; w += dir * perFrame) out.push(w);
    out.push(to);
    return out;
  };

  /** Each frame's gap between the divider and the row's right edge, against the rest gap. */
  const followOf = (trace: FeelTrace) => {
    const painted = trace.frames.filter((f) => f.boxes.pane && f.boxes.tools);
    const gap = (f: (typeof painted)[number]) =>
      f.boxes.pane!.x + f.boxes.pane!.w - (f.boxes.tools!.x + f.boxes.tools!.w);
    const rest = gap(painted[0]!);
    const errors = painted.map((f) => Math.abs(gap(f) - rest));
    const overflow = Math.max(0, ...painted.map((f) => f.boxes.pane!.x - f.boxes.tools!.x));
    const lagFrames = errors.filter((e) => e > 0.5).length;
    const shift = trace.frames.reduce((sum, f) => sum + f.shift, 0);
    const moreGone = painted.filter((f) => !f.boxes.more || f.boxes.more.w < 1).length;
    // A button jumping inside the row: its place from the row's right edge changing between frames by more than
    // the divider moved (a fold that drops a whole button at once, an icon reflowing). The page's own layout
    // shift score counts the divider's move itself (the other pane and this row both move), so it is a number
    // here, not a verdict.
    let jump = 0;
    for (let i = 1; i < painted.length; i++) {
      const [a, b] = [painted[i - 1]!, painted[i]!];
      const moved = Math.abs(a.boxes.pane!.w - b.boxes.pane!.w);
      for (const tool of ["browser", "terminal", "panel"]) {
        const [x, y] = [a.boxes[tool], b.boxes[tool]];
        if (!x || !y || x.w < 1 || y.w < 1) continue;
        const from = (f: typeof a, box: NonNullable<typeof x>) => f.boxes.tools!.x + f.boxes.tools!.w - (box.x + box.w);
        jump = Math.max(jump, Math.abs(from(b, y) - from(a, x)) - moved);
      }
    }
    return {
      frames: painted.length,
      maxError: Math.max(...errors),
      lagFrames,
      overflow,
      shift,
      moreGone,
      jump: Math.max(0, jump),
    };
  };

  /** The frame index each tool first stopped showing (whole, not shrinking), -1 if it never did. */
  const leftAt = (trace: FeelTrace, state: string) => trace.frames.findIndex((f) => f.states[state] === null);

  const run = (name: string, perFrame: number, burst = false) =>
    testFor(name)(
      `divider ${name}: the row follows on every frame, tools leave Browser, Terminal, Session Info, ••• stays`,
      async () => {
        const verdicts = await scenario(name, async (page, v) => {
          const start = await page.evaluate(
            (pane) => document.querySelector(pane)!.getBoundingClientRect().width,
            PANE,
          );
          const small = 150;
          let widths = [...ramp(start, small, perFrame), ...ramp(small, start, perFrame)];
          if (burst) widths = widths.filter((_, i) => i % 6 === 0 || i === widths.length - 1);
          const inTrace = await record(page, SPEC, () => moveDivider(page, ramp(start, small, perFrame)));
          await frames(page, 4);
          const outTrace = await record(page, SPEC, () => moveDivider(page, ramp(small, start, perFrame)));
          const both = burst ? await record(page, SPEC, () => moveDivider(page, widths)) : undefined;
          const shrinkIn = followOf(inTrace);
          const growOut = followOf(outTrace);
          const all = both ? followOf(both) : undefined;
          for (const [label, r] of [
            ["in", shrinkIn],
            ["out", growOut],
            ...(all ? ([["burst", all]] as const) : []),
          ] as const) {
            v.atMost(`${label}: ••• off its rest gap from the divider (max)`, r.maxError, 1, " px");
            v.atMost(`${label}: frames off the divider by over 0.5 px`, r.lagFrames, 0);
            v.atMost(`${label}: row past the pane's left edge`, r.overflow, 0.5, " px");
            v.atMost(`${label}: a button jumping in the row, past the divider's step (max)`, r.jump, 1, " px");
            v.atMost(`${label}: frames without •••`, r.moreGone, 0);
          }
          for (const tool of ["browser", "terminal", "panel"]) {
            v.atMost(`in: ${tool} leaves once`, flips(inTrace, tool), 1);
            v.atMost(`out: ${tool} comes back once`, flips(outTrace, tool), 1);
          }
          const order = ["browser", "terminal", "panel"].map((t) => leftAt(inTrace, t));
          v.atLeast(
            "in: Browser, then Terminal, then Session Info leave (in order)",
            Number(order.every((at, i) => at >= 0 && (i === 0 || at >= order[i - 1]!))),
            1,
          );
          return { perFrame, start, small, order, shrinkIn, growOut, ...(all ? { burst: all } : {}) };
        });
        expectPass(verdicts);
      },
    );

  run("slow-2px", 2);
  run("fast-12px", 12);
  run("burst-72px", 12, true);
});
