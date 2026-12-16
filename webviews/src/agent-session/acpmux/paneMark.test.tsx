// The page's loading mark is the host's, at its size and in its place, so the handoff from the native
// cover to the page draws one mark that never shrinks or moves (Leo, 2026-12-08: "i saw the usual loading
// spinner then it shrunk to a smaller loading spinner?").
import { expect, test } from "bun:test";
import fs from "node:fs";
import path from "node:path";
import { renderToStaticMarkup } from "react-dom/server";
import { PaneSpinner } from "./PaneMark";
import { PANE_MARK, paneMarkBox, paneRing } from "./paneMarkGeometry";

const repo = path.resolve(import.meta.dir, "../../../..");
const swift = (file: string) => fs.readFileSync(path.join(repo, "Packages/macOS/CmuxNext/Sources", file), "utf8");
const number = (source: string, pattern: RegExp) => Number(source.match(pattern)?.[1]);

test("the page's mark has the host's slot, opacity, stroke and arc", () => {
  // Every pane's loading mark (terminal, agent chat, remote, Mac screen) is PaneLoadingMark (Leo, 2026-12-13:
  // "there are different loading spinners between terminal and agent gui, esp on restart to install").
  const mark = swift("CmuxNextDesign/StatusIndicator/PaneLoadingMark.swift");
  expect(number(mark, /static let defaultSide: CGFloat = ([\d.]+)/)).toBe(PANE_MARK.side);
  expect(number(mark, /static let defaultOpacity: CGFloat = ([\d.]+)/)).toBe(PANE_MARK.opacity);
  expect(swift("CmuxNextAgentPane/AgentPaneView+Loading.swift")).toContain("PaneLoadingMark.side");
  const state = swift("CmuxNextDesignTokens/StatusIndicator/StatusIndicatorState.swift");
  expect(number(state, /public var thickness: CGFloat = ([\d.]+)/)).toBe(PANE_MARK.thickness);
  expect(
    number(swift("CmuxNextDesign/StatusIndicator/StatusIndicatorAppearance.swift"), /arcLength: Double = ([\d.]+)/),
  ).toBe(PANE_MARK.arc);
});

test("its ring is the host's ring, at the host's opacity", () => {
  const { radius } = paneRing();
  // The host: StatusGlyphGeometry.ringPath, min(side) / 2 - thickness / 2.
  expect(radius).toBe(PANE_MARK.side / 2 - PANE_MARK.thickness / 2);
  const markup = renderToStaticMarkup(<PaneSpinner />);
  expect(markup).toContain(`width="${PANE_MARK.side}"`);
  expect(markup).toContain(`height="${PANE_MARK.side}"`);
  expect(markup).toContain(`r="${radius}"`);
  expect(markup).toContain(`stroke-width="${PANE_MARK.thickness}"`);
  expect(markup).toContain(`opacity="${PANE_MARK.opacity}"`);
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

test("every native pane loading mark is PaneLoadingMark, never a spinner sized or faded on its own", () => {
  for (const file of [
    "CmuxNextTerminal/TerminalStatusBanner.swift",
    "CmuxNextAgentPane/AgentPaneView+Loading.swift",
    "CmuxNextRemoteView/Pane/RemoteStateCard.swift",
    "CmuxNextMacScreen/MacScreenViewerLook+BBody.swift",
  ]) {
    const source = swift(file);
    expect(source).toContain("PaneLoadingMark");
    expect(source).not.toMatch(/(markSide|spinnerSide): CGFloat = [\d.]+/);
    expect(source).not.toMatch(/(spinner|indicator|made|mark)\.alphaValue = [\d.]+/);
  }
});
