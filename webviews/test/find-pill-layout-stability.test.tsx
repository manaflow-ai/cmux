// Verifies that typing in any Cmd-F find bar (Chat, Diff, Editor, Markdown) causes 0.00px
// horizontal layout shift as the match-count status changes ("" -> "1 of 18" -> "123 of 456" ->
// "No results" -> "No matches" -> long counts), and that narrow panes clamp cleanly.
//
// Real Chromium from Playwright; CI fails the file when it cannot launch (requireBrowserLane).
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import { readFileSync } from "node:fs";
import path from "node:path";
import { renderToStaticMarkup } from "react-dom/server";
import { chromium, type Browser, type Page } from "playwright";
import { Icon, type IconName } from "../src/icons";
import { FindPill, type FindPillIconRole } from "../src/ui/FindPill";
import { requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("find-pill-layout-stability.test.tsx", async () => {
  setDefaultTimeout(60_000);
  const icons = {
    search: "search",
    previous: "chevronUp",
    next: "chevronDown",
    close: "close",
  } as const satisfies Record<FindPillIconRole, IconName>;
  const src = path.resolve(import.meta.dir, "../src");
  const readCss = (rel: string) => readFileSync(path.join(src, rel), "utf8");

  const tokensCss = `:root {
    --font-ui: -apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif;
    --text-body: 13px;
    --text-body--letter-spacing: 0;
    --text-detail: 12px;
    --text-detail--letter-spacing: 0;
    --text-caption: 11px;
    --text-caption--letter-spacing: 0;
    --ds-space-fixed-1: 4px;
    --layer-sticky: 10;
    --layer-overlay: 40;
  }
  body { margin: 0; }`;

  const findPillCss = readCss("ui/findPill.css");
  const chatCss = `${tokensCss}\n${findPillCss}\n${readCss("agent-session/acpmux/conversation/conversation.css")}`;
  const diffCss = `${tokensCss}\n${findPillCss}\n${readCss("styles.css")}`;
  const editorCss = `${tokensCss}\n${findPillCss}\n${readCss("pages/editor/styles.css")}`;
  const markdownCss = `${tokensCss}\n${findPillCss}\n${readCss("pages/markdown/styles.css")}`;

  const none = () => undefined;
  const baseLabels = { placeholder: "Find", previous: "Previous", next: "Next", close: "Close" };

  type Rect = { left: number; right: number; top: number; bottom: number; width: number; height: number };
  type Snapshot = {
    pill: Rect;
    icon: Rect;
    field: Rect;
    count: Rect;
    separators: Rect[];
    buttons: Rect[];
    controls: Array<{ name: string; left: number; right: number }>;
  };

  async function measure(page: Page): Promise<Snapshot> {
    return page.evaluate(() => {
      const toRect = (el: Element): Rect => {
        const r = el.getBoundingClientRect();
        return { left: r.left, right: r.right, top: r.top, bottom: r.bottom, width: r.width, height: r.height };
      };
      const pill = document.querySelector(".find-pill")!;
      return {
        pill: toRect(pill),
        icon: toRect(pill.querySelector(".find-pill__icon")!),
        field: toRect(pill.querySelector(".find-pill__field")!),
        count: toRect(pill.querySelector(".find-pill__count")!),
        separators: [...pill.querySelectorAll(".find-pill__separator")].map(toRect),
        buttons: [...pill.querySelectorAll(".find-pill__button")].map(toRect),
        controls: [...pill.querySelectorAll("button, input")].map((el) => {
          const r = el.getBoundingClientRect();
          return { name: el.getAttribute("aria-label") ?? el.className, left: r.left, right: r.right };
        }),
      };
    });
  }

  async function setStatus(page: Page, text: string, noMatches: boolean) {
    await page.evaluate(
      ({ nextText, nextNoMatches }) => {
        const count = document.querySelector<HTMLElement>(".find-pill__count")!;
        count.textContent = nextText;
        if (nextNoMatches) count.setAttribute("data-none", "");
        else count.removeAttribute("data-none");
      },
      { nextText: text, nextNoMatches: noMatches },
    );
  }

  function expectZeroShift(baseline: Snapshot, current: Snapshot, checkCountLeft: boolean) {
    expect(Math.abs(current.pill.left - baseline.pill.left)).toBeLessThan(0.01);
    expect(Math.abs(current.pill.right - baseline.pill.right)).toBeLessThan(0.01);
    expect(Math.abs(current.pill.width - baseline.pill.width)).toBeLessThan(0.01);
    expect(Math.abs(current.icon.left - baseline.icon.left)).toBeLessThan(0.01);
    expect(Math.abs(current.icon.right - baseline.icon.right)).toBeLessThan(0.01);
    expect(Math.abs(current.field.left - baseline.field.left)).toBeLessThan(0.01);
    expect(Math.abs(current.count.top - baseline.count.top)).toBeLessThan(0.01);
    expect(Math.abs(current.count.height - baseline.count.height)).toBeLessThan(0.01);
    expect(Math.abs(current.count.right - baseline.count.right)).toBeLessThan(0.01);
    if (checkCountLeft) {
      expect(Math.abs(current.count.left - baseline.count.left)).toBeLessThan(0.01);
    }
    expect(current.separators.length).toBe(baseline.separators.length);
    for (let i = 0; i < baseline.separators.length; i += 1) {
      expect(Math.abs(current.separators[i]!.left - baseline.separators[i]!.left)).toBeLessThan(0.01);
      expect(Math.abs(current.separators[i]!.right - baseline.separators[i]!.right)).toBeLessThan(0.01);
    }
    expect(current.buttons.length).toBe(baseline.buttons.length);
    for (let i = 0; i < baseline.buttons.length; i += 1) {
      expect(Math.abs(current.buttons[i]!.left - baseline.buttons[i]!.left)).toBeLessThan(0.01);
      expect(Math.abs(current.buttons[i]!.right - baseline.buttons[i]!.right)).toBeLessThan(0.01);
    }
  }

  const transitions: Array<{ status: string; noMatches: boolean; withinMin: boolean }> = [
    { status: "", noMatches: false, withinMin: true },
    { status: "1 of 18", noMatches: false, withinMin: true },
    { status: "123 of 456", noMatches: false, withinMin: true },
    { status: "No results", noMatches: true, withinMin: true },
    { status: "No matches", noMatches: true, withinMin: true },
    { status: "1,234 of 5,678", noMatches: false, withinMin: false },
    { status: "Invalid pattern", noMatches: true, withinMin: false },
    { status: "", noMatches: false, withinMin: true },
  ];

  const renderChat = () =>
    renderToStaticMarkup(
      <div className="acpmux-find">
        <div className="acpmux-find__bar">
          <FindPill
            query="retry"
            onQueryChange={none}
            status=""
            noMatches={false}
            canStep={false}
            onNext={none}
            onPrevious={none}
            onClose={none}
            labels={baseLabels}
            icon={(role) => <Icon name={icons[role]} />}
          />
        </div>
      </div>,
    );

  const renderDiff = () =>
    renderToStaticMarkup(
      <div id="diff-find-anchor">
        <FindPill
          query="needle"
          onQueryChange={none}
          status=""
          noMatches={false}
          canStep={false}
          onNext={none}
          onPrevious={none}
          onClose={none}
          ids={{ root: "diff-find-bar", field: "diff-find-input", count: "diff-find-count" }}
          labels={baseLabels}
          icon={(role) => <Icon name={icons[role]} />}
        />
      </div>,
    );

  const renderEditor = (replaceOpen: boolean) =>
    renderToStaticMarkup(
      <div className="ed-find">
        <FindPill
          query="alpha"
          onQueryChange={none}
          status=""
          noMatches={false}
          canStep={false}
          onNext={none}
          onPrevious={none}
          onClose={none}
          matchCase={false}
          onMatchCaseChange={none}
          labels={{ ...baseLabels, matchCase: "Match Case" }}
          icon={(role) => <Icon name={icons[role]} />}
          replace={{
            open: replaceOpen,
            value: "",
            onChange: none,
            onReplace: none,
            onReplaceAll: none,
            onToggle: none,
            labels: { field: "Replace", replace: "Replace", replaceAll: "All", toggle: "Toggle Replace" },
          }}
        />
      </div>,
    );

  const renderMarkdown = () =>
    renderToStaticMarkup(
      <div className="md-find">
        <FindPill
          query="heading"
          onQueryChange={none}
          status=""
          noMatches={false}
          canStep={false}
          onNext={none}
          onPrevious={none}
          onClose={none}
          matchCase={false}
          onMatchCaseChange={none}
          ids={{ root: "md-find-bar", field: "md-find-input", count: "md-find-count" }}
          labels={{ ...baseLabels, matchCase: "Match Case" }}
          icon={(role) => <Icon name={icons[role]} />}
        />
      </div>,
    );

  let browser: Browser;
  beforeAll(async () => {
    browser = await chromium.launch({ headless: true });
  });
  afterAll(async () => {
    await browser?.close();
  });

  const surfaces: Array<{
    name: string;
    css: string;
    html: (paneStyle?: string) => string;
    widths: number[];
  }> = [
    {
      name: "Chat find bar",
      css: chatCss,
      html: (paneStyle = "") =>
        `<div style="position: relative; width: 100%; height: 200px; ${paneStyle}">${renderChat()}</div>`,
      widths: [800, 360, 260],
    },
    {
      name: "Diff find bar",
      css: diffCss,
      html: () => `<div id="viewer" style="width: 100%; height: 200px">${renderDiff()}</div>`,
      widths: [800, 360, 260],
    },
    {
      name: "Editor find bar (single row)",
      css: editorCss,
      html: () => `<div class="ed-frame" style="height: 200px">${renderEditor(false)}</div>`,
      widths: [800, 360, 300],
    },
    {
      name: "Editor find bar (replace open)",
      css: editorCss,
      html: () => `<div class="ed-frame" style="height: 200px">${renderEditor(true)}</div>`,
      widths: [800, 360, 300],
    },
    {
      name: "Markdown find bar",
      css: markdownCss,
      html: () => `<div style="position: relative; width: 100%; height: 200px">${renderMarkdown()}</div>`,
      widths: [800, 360, 280],
    },
  ];

  describe("Cmd+F find bar horizontal layout stability", () => {
    for (const surface of surfaces) {
      for (const width of surface.widths) {
        test(`${surface.name} stays 0.00px stationary across count transitions at ${width}px`, async () => {
          const page = await browser.newPage({ viewport: { width, height: 200 } });
          await page.emulateMedia({ reducedMotion: "reduce" });
          await page.setContent(`<style>${surface.css}</style>${surface.html()}`);
          const baseline = await measure(page);
          const inset = 10;
          expect(baseline.pill.left).toBeGreaterThanOrEqual(inset - 0.5);
          expect(baseline.pill.right).toBeLessThanOrEqual(width - inset + 0.5);
          expect(
            baseline.controls.filter((c) => c.left < baseline.pill.left - 0.5 || c.right > baseline.pill.right + 0.5),
          ).toEqual([]);

          for (const step of transitions) {
            await setStatus(page, step.status, step.noMatches);
            const current = await measure(page);
            expectZeroShift(baseline, current, step.withinMin);
            expect(current.pill.left).toBeGreaterThanOrEqual(inset - 0.5);
            expect(current.pill.right).toBeLessThanOrEqual(width - inset + 0.5);
          }
          await page.close();
        });
      }
    }

    test("Chat find bar stays stationary and clear of Session Info when narrowed", async () => {
      const width = 740;
      const clear = 320;
      const page = await browser.newPage({ viewport: { width, height: 200 } });
      await page.emulateMedia({ reducedMotion: "reduce" });
      await page.setContent(
        `<style>${chatCss}</style><div style="position: relative; width: 100%; height: 200px; --acpmux-session-info-clear: ${clear}px">${renderChat()}</div>`,
      );
      const baseline = await measure(page);
      expect(baseline.pill.left).toBeGreaterThanOrEqual(9.5);
      expect(baseline.pill.right).toBeLessThanOrEqual(width - clear - 9.5);

      for (const step of transitions) {
        await setStatus(page, step.status, step.noMatches);
        const current = await measure(page);
        expectZeroShift(baseline, current, step.withinMin);
      }
      await page.close();
    });

    test("Editor find bar keeps pill width and input left stationary when toggling Replace", async () => {
      const page = await browser.newPage({ viewport: { width: 800, height: 200 } });
      await page.emulateMedia({ reducedMotion: "reduce" });
      await page.setContent(
        `<style>${editorCss}</style><div class="ed-frame" style="height: 200px">${renderEditor(false)}</div>`,
      );
      const single = await measure(page);
      await page.setContent(
        `<style>${editorCss}</style><div class="ed-frame" style="height: 200px">${renderEditor(true)}</div>`,
      );
      const expanded = await measure(page);
      await page.close();

      expect(Math.abs(expanded.pill.left - single.pill.left)).toBeLessThan(0.01);
      expect(Math.abs(expanded.pill.right - single.pill.right)).toBeLessThan(0.01);
      expect(Math.abs(expanded.pill.width - single.pill.width)).toBeLessThan(0.01);
      expect(Math.abs(expanded.icon.left - single.icon.left)).toBeLessThan(0.01);
      expect(Math.abs(expanded.field.left - single.field.left)).toBeLessThan(0.01);
    });
  });
});
