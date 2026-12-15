// The page's loading mark is the host's, at its size and in its place, so the handoff from the native
// cover to the page draws one mark that never shrinks or moves (Leo, 2026-12-08: "i saw the usual loading
// spinner then it shrunk to a smaller loading spinner?").
import { expect, test } from "bun:test";
import fs from "node:fs";
import path from "node:path";
import { JSDOM } from "jsdom";
import { renderToStaticMarkup } from "react-dom/server";
import { drawChatLoadCue } from "./chatSnapshot/paint";
import { PaneSpinner } from "./PaneMark";
import { PANE_MARK, paneMarkBox, paneRing } from "./paneMarkGeometry";

const repo = path.resolve(import.meta.dir, "../../../..");
const swift = (file: string) => fs.readFileSync(path.join(repo, "Packages/macOS/CmuxNext/Sources", file), "utf8");
const number = (source: string, pattern: RegExp) => Number(source.match(pattern)?.[1]);

test("the page's mark has the host's slot, stroke and arc", () => {
  expect(
    number(swift("CmuxNextAgentPane/AgentPaneView+Loading.swift"), /static let markSide: CGFloat = ([\d.]+)/),
  ).toBe(PANE_MARK.side);
  const state = swift("CmuxNextDesignTokens/StatusIndicator/StatusIndicatorState.swift");
  expect(number(state, /public var thickness: CGFloat = ([\d.]+)/)).toBe(PANE_MARK.thickness);
  expect(
    number(swift("CmuxNextDesign/StatusIndicator/StatusIndicatorAppearance.swift"), /arcLength: Double = ([\d.]+)/),
  ).toBe(PANE_MARK.arc);
});

test("its ring is the host's ring: 16.5 across, not the 13 px of the transcript's old spinner", () => {
  const { radius } = paneRing();
  // The host: StatusGlyphGeometry.ringPath, min(side) / 2 - thickness / 2.
  expect(radius).toBe(PANE_MARK.side / 2 - PANE_MARK.thickness / 2);
  const markup = renderToStaticMarkup(<PaneSpinner />);
  expect(markup).toContain(`width="${PANE_MARK.side}"`);
  expect(markup).toContain(`height="${PANE_MARK.side}"`);
  expect(markup).toContain(`r="${radius}"`);
  expect(markup).toContain(`stroke-width="${PANE_MARK.thickness}"`);
  // The old one: Spinner size 20, its arc r 5.25 in a 16 box, 13.1 px across.
  expect(radius * 2).toBeGreaterThan(((5.25 * 20) / 16) * 2 + 3);
});

test("the saved history's loading cue draws the same pane spinner before React loads", () => {
  const doc = new JSDOM(`<div class="acpmux-spacer"><div class="acpmux-thread"></div></div>`).window.document;
  drawChatLoadCue(doc);
  expect(doc.querySelector("[data-chat-load-cue]")).toBeNull();
  doc.querySelector(".acpmux-thread")!.innerHTML = '<div class="acpmux-row" data-row-id="last"></div>';
  drawChatLoadCue(doc);
  const ring = doc.querySelector("[data-chat-load-cue] > svg");
  const pane = new JSDOM(renderToStaticMarkup(<PaneSpinner />)).window.document.querySelector("svg");
  expect(ring?.isEqualNode(pane)).toBe(true);
});

test("it sits in the host cover's box: the pane below the tab row, centered", () => {
  expect(paneMarkBox(0)).toEqual({ top: 0, left: 0, right: 0, bottom: 0 });
  expect(paneMarkBox(28)).toEqual({ top: 28, left: 0, right: 0, bottom: 0 });
  // The host trims the same height (AgentPaneTabRow.belowTabRowFrame) and centers its mark in what is left.
  const css = fs.readFileSync(path.join(import.meta.dir, "conversation/conversation.css"), "utf8");
  const rule = css.slice(css.indexOf(".acpmux-pane-mark {"), css.indexOf("}", css.indexOf(".acpmux-pane-mark {")));
  expect(rule).toContain("position: fixed");
  expect(rule).toContain("place-items: center");
});

test("every launch-time loading mark is the pane mark, never a smaller spinner", () => {
  for (const file of ["PaneLoadingMark.tsx", "transcript/transcriptShell.tsx"]) {
    const source = fs.readFileSync(path.join(import.meta.dir, file), "utf8");
    expect(source).toContain("PaneMark");
    expect(source).not.toMatch(/acpmux-(pane|transcript)-loading"[^>]*>\s*<(Wait)?Spinner/);
  }
});
