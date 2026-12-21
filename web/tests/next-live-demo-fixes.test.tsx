import { describe, expect, test } from "bun:test";
import { renderToStaticMarkup } from "react-dom/server";
import { XHomePage } from "../app/[locale]/(landing)/next/live-demo/browser-pages-x";
import { computeWindowPopoverPosition } from "../app/[locale]/(landing)/next/live-demo/demo-popover-portal";
import { INITIAL_WORKSPACES } from "../app/[locale]/(landing)/next/live-demo/interactive-data";
import { InteractiveSidebar } from "../app/[locale]/(landing)/next/live-demo/interactive-sidebar";
import {
  computeDropPreview,
  createBrowserTabItem,
  createNewTabItem,
  moveTabWithDrop,
  ROOT_DROP_PANE_ID,
  type LayoutNode,
} from "../app/[locale]/(landing)/next/live-demo/pane-tree";

const noop = () => {};

function rect(left: number, top: number, width: number, height: number): DOMRect {
  return {
    left,
    top,
    width,
    height,
    right: left + width,
    bottom: top + height,
    x: left,
    y: top,
    toJSON: () => ({}),
  };
}

describe("/next live demo popover portal positioning", () => {
  test("maps scaled window coordinates and aligns right edge to trigger", () => {
    // Stage scaled by 0.5 at offset (100, 50): 1180x710 renders as 590x355.
    const pos = computeWindowPopoverPosition({
      windowRect: rect(100, 50, 590, 355),
      triggerRect: rect(100 + 800 * 0.5, 50 + 260 * 0.5, 160 * 0.5, 26 * 0.5),
      popoverWidth: 384,
      popoverHeight: 252,
      placement: "below",
      align: "end",
    });

    expect(pos).toEqual({
      left: 576,
      top: 292,
      placement: "below",
    });
  });

  test("flips above when below would overflow the bottom of the window", () => {
    const pos = computeWindowPopoverPosition({
      windowRect: rect(0, 0, 1180, 710),
      triggerRect: rect(700, 620, 180, 26),
      popoverWidth: 384,
      popoverHeight: 252,
      placement: "below",
      align: "end",
    });

    expect(pos).toEqual({
      left: 496,
      bottom: 96,
      placement: "above",
    });
  });

  test("clamps left inside window bounds for narrow panes", () => {
    const pos = computeWindowPopoverPosition({
      windowRect: rect(0, 0, 1180, 710),
      triggerRect: rect(120, 660, 120, 28),
      popoverWidth: 384,
      popoverHeight: 252,
      placement: "above",
      align: "end",
    });

    expect(pos).toEqual({
      left: 8,
      bottom: 56,
      placement: "above",
    });
  });
});

describe("/next live demo sidebar workspace consistency", () => {
  test("keeps the first workspace title identical whether selected or left", () => {
    const renderSidebar = (activeId: string) =>
      renderToStaticMarkup(
        <InteractiveSidebar
          workspaces={INITIAL_WORKSPACES}
          activeId={activeId}
          showNewTabRow={false}
          onToggleSidebar={noop}
          onSelectChief={noop}
          onSelectWorkspace={noop}
          onOpenNewTab={noop}
          onOpenPalette={noop}
        />,
      );

    const activeHtml = renderSidebar("greeting");
    const inactiveHtml = renderSidebar("new-window-styles");

    expect(activeHtml).toContain("Fix rate limiter race");
    expect(activeHtml).not.toContain("git diff");
    expect(inactiveHtml).toContain("Fix rate limiter race");
    expect(inactiveHtml).not.toContain("git diff");
  });
});

describe("/next live demo X avatars", () => {
  test("renders profile photos for Peter Steinberger, default X avatar for Maya Lin, and cmux v2 trend", () => {
    const html = renderToStaticMarkup(<XHomePage />);
    expect(html).toContain('src="/avatars/steipete.jpg"');
    expect(html).toContain("Peter Steinberger");
    expect(html).toContain('src="/next/live/x-default-avatar.png"');
    expect(html).toContain("Maya Lin");
    expect(html).toContain("cmux v2");
    expect(html).not.toContain("GPT-6.1 Sol");
  });
});

describe("/next live demo final-layout drop preview", () => {
  test("shows a full-height 50/50 split when dragging a sole bottom tab onto the right edge of the top pane", () => {
    const prTab = createBrowserTabItem("github-pr", "tab-pr");
    const xTab = createBrowserTabItem("x-home", "tab-x");
    const ntTab = createNewTabItem("tab-nt");
    const layout: LayoutNode = {
      type: "split",
      id: "split-root",
      axis: "vertical",
      ratio: 0.5,
      first: { type: "pane", id: "pane-top", tabs: [prTab, xTab], activeTabId: xTab.id },
      second: { type: "pane", id: "pane-bottom", tabs: [ntTab], activeTabId: ntTab.id },
    };

    const preview = computeDropPreview(layout, "pane-bottom", ntTab.id, "pane-top", "right");
    expect(preview).toEqual({
      target: { x: 0.5, y: 0, w: 0.5, h: 1 },
      companions: [{ id: "pane-top", rect: { x: 0, y: 0, w: 0.5, h: 1 } }],
    });
  });

  test("only outlines panes that move or resize when source pane keeps another tab", () => {
    const prTab = createBrowserTabItem("github-pr", "tab-pr");
    const xTab = createBrowserTabItem("x-home", "tab-x");
    const ntTab = createNewTabItem("tab-nt");
    const layout: LayoutNode = {
      type: "split",
      id: "split-root",
      axis: "horizontal",
      ratio: 0.5,
      first: { type: "pane", id: "pane-left", tabs: [prTab, xTab], activeTabId: xTab.id },
      second: { type: "pane", id: "pane-right", tabs: [ntTab], activeTabId: ntTab.id },
    };

    const preview = computeDropPreview(layout, "pane-left", xTab.id, "pane-right", "top");
    expect(preview).toEqual({
      target: { x: 0.5, y: 0, w: 0.5, h: 0.5 },
      companions: [{ id: "pane-right", rect: { x: 0.5, y: 0.5, w: 0.5, h: 0.5 } }],
    });
  });

  test("predicts equal thirds when splitting a two-column layout into three columns", () => {
    const prTab = createBrowserTabItem("github-pr", "tab-pr");
    const xTab = createBrowserTabItem("x-home", "tab-x");
    const ntTab = createNewTabItem("tab-nt");
    const layout: LayoutNode = {
      type: "split",
      id: "split-root",
      axis: "horizontal",
      ratio: 0.5,
      first: { type: "pane", id: "pane-left", tabs: [prTab, xTab], activeTabId: xTab.id },
      second: { type: "pane", id: "pane-right", tabs: [ntTab], activeTabId: ntTab.id },
    };

    const preview = computeDropPreview(layout, "pane-left", xTab.id, "pane-right", "right");
    expect(preview).not.toBeNull();
    expect(preview!.target.x).toBeCloseTo(2 / 3, 5);
    expect(preview!.target.w).toBeCloseTo(1 / 3, 5);
    expect(preview!.target.h).toBe(1);
    expect(preview!.companions).toHaveLength(2);
    expect(preview!.companions[0].id).toBe("pane-left");
    expect(preview!.companions[0].rect.w).toBeCloseTo(1 / 3, 5);
    expect(preview!.companions[1].id).toBe("pane-right");
    expect(preview!.companions[1].rect.x).toBeCloseTo(1 / 3, 5);
    expect(preview!.companions[1].rect.w).toBeCloseTo(1 / 3, 5);
  });

  test("highlights only the target pane body for center joins", () => {
    const prTab = createBrowserTabItem("github-pr", "tab-pr");
    const ntTab = createNewTabItem("tab-nt");
    const layout: LayoutNode = {
      type: "split",
      id: "split-root",
      axis: "vertical",
      ratio: 0.5,
      first: { type: "pane", id: "pane-top", tabs: [prTab], activeTabId: prTab.id },
      second: { type: "pane", id: "pane-bottom", tabs: [ntTab], activeTabId: ntTab.id },
    };

    const preview = computeDropPreview(layout, "pane-bottom", ntTab.id, "pane-top", "center");
    expect(preview).toEqual({
      target: { x: 0, y: 0, w: 1, h: 0.5 },
      companions: [],
      targetBelowTabbar: true,
    });
  });

  test("splits the full workspace height 50/50 when dropping on the outer root right edge", () => {
    const prTab = createBrowserTabItem("github-pr", "tab-pr");
    const xTab = createBrowserTabItem("x-home", "tab-x");
    const ntTab = createNewTabItem("tab-nt");
    const layout: LayoutNode = {
      type: "split",
      id: "split-root",
      axis: "vertical",
      ratio: 0.5,
      first: { type: "pane", id: "pane-top", tabs: [prTab, xTab], activeTabId: xTab.id },
      second: { type: "pane", id: "pane-bottom", tabs: [ntTab], activeTabId: ntTab.id },
    };

    const preview = computeDropPreview(layout, "pane-top", xTab.id, ROOT_DROP_PANE_ID, "right");
    expect(preview).toEqual({
      target: { x: 0.5, y: 0, w: 0.5, h: 1 },
      companions: [
        { id: "pane-top", rect: { x: 0, y: 0, w: 0.5, h: 0.5 } },
        { id: "pane-bottom", rect: { x: 0, y: 0.5, w: 0.5, h: 0.5 } },
      ],
    });

    const landed = moveTabWithDrop(layout, "pane-top", xTab.id, ROOT_DROP_PANE_ID, "right");
    expect(landed.type).toBe("split");
    if (landed.type === "split") {
      expect(landed.axis).toBe("horizontal");
      expect(landed.ratio).toBe(0.5);
      expect(landed.second.type).toBe("pane");
    }
  });

  test("suppresses no-op previews even on non-equalized split ratios and preserves tabs on invalid targets", () => {
    const prTab = createBrowserTabItem("github-pr", "tab-pr");
    const ntTab = createNewTabItem("tab-nt");
    const layout: LayoutNode = {
      type: "split",
      id: "split-root",
      axis: "vertical",
      ratio: 0.535,
      first: { type: "pane", id: "pane-top", tabs: [prTab], activeTabId: prTab.id },
      second: { type: "pane", id: "pane-bottom", tabs: [ntTab], activeTabId: ntTab.id },
    };

    expect(computeDropPreview(layout, "pane-bottom", ntTab.id, ROOT_DROP_PANE_ID, "bottom")).toBeNull();
    expect(computeDropPreview(layout, "pane-bottom", ntTab.id, ROOT_DROP_PANE_ID, "right")).toEqual({
      target: { x: 0.5, y: 0, w: 0.5, h: 1 },
      companions: [{ id: "pane-top", rect: { x: 0, y: 0, w: 0.5, h: 1 } }],
    });
    expect(moveTabWithDrop(layout, "pane-bottom", ntTab.id, ROOT_DROP_PANE_ID, "center")).toBe(layout);
    expect(moveTabWithDrop(layout, "pane-bottom", ntTab.id, "missing-pane", "right")).toBe(layout);
  });
});
