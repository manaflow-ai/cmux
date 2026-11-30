import { describe, expect, test } from "bun:test";
import type React from "react";
import type { AcpmuxRow } from "../model";
import { RowFrameCache } from "../conversation/rowFrameCache";
import { HELD_CONTENT_VIEWS, holdsDrawnContent } from "../conversation/offscreenRows";
import { LoadFadeWindow } from "../../shared/loadFade";
import { OlderRowFade } from "./OlderRowFade";
import { drawRowFrames, type RowFrameSources } from "./rowFrames";

const ROW_HEIGHT = 100;
const VIEW_HEIGHT = 800;
const noop = () => {};

const reply = (version: number): AcpmuxRow => ({
  id: "live",
  version,
  at: 1,
  kind: "assistant",
  text: "token ".repeat(version),
});

// 400 settled replies above one streaming reply at the end: the reply's top is 40,000 px down.
const rowsWith = (live: AcpmuxRow): AcpmuxRow[] => [
  ...Array.from({ length: 400 }, (_, index) => ({
    id: `r${index}`,
    version: 1,
    at: 0,
    kind: "assistant",
    text: `Reply ${index}.`,
  })),
  live,
];

const geometry = {
  topAt: (index: number) => index * ROW_HEIGHT,
  gapAt: () => 0,
  heightAt: () => ROW_HEIGHT,
};

const sources: RowFrameSources = {
  entering: { current: new Set<string>() },
  loadFade: new LoadFadeWindow(() => 0),
  older: new OlderRowFade(() => null),
};

const shared = {
  registry: {},
  setSizeRef: { current: "" },
  expanded: new Set<string>(),
  sentPromptIds: new Set<string>(),
  selectedRows: new Set<number>(),
};

// The live row is held mounted (mountedRanges takes it in whatever the view's offset) while the
// view sits at `viewTop`.
const draw = (cache: RowFrameCache, rows: AcpmuxRow[], viewTop: number) =>
  drawRowFrames(cache, sources, {
    rows,
    mountedRanges: [{ first: rows.length - 1, last: rows.length }],
    skipSettledRows: false,
    settledBefore: 0,
    geometry,
    viewTop,
    viewHeight: VIEW_HEIGHT,
    shelfAbove: 0,
    frameKey: "k",
    registry: shared.registry,
    setSizeRef: shared.setSizeRef,
    rowWidth: 600,
    expanded: shared.expanded as never,
    observer: undefined,
    queueDrawn: noop as never,
    sentPromptIds: shared.sentPromptIds,
    enters: false,
    onEntered: noop,
    loadFades: false,
    onLoadFaded: noop,
    onOlderShown: noop,
    activeRowId: undefined,
    selectedRows: shared.selectedRows,
    tabStopId: undefined,
    finalFooter: undefined,
    onFocus: noop,
    onRowKeyDown: noop,
    onToggleActivity: noop,
    onOpenDiff: undefined,
    streams: true,
    sessionId: "s",
    githubRepository: undefined,
    rowRepositories: undefined,
    scopeAt: () => undefined,
  });

// The row the frame's content (RowContent: the markdown subtree) is given.
const contentRow = (frame: React.ReactElement) =>
  ((frame.props as { children: React.ReactElement }).children.props as { row: AcpmuxRow }).row;

describe("a live row held mounted far from the view", () => {
  test("keeps the content it drew while tokens stream, and draws the newest once the reader comes near", () => {
    const cache = new RowFrameCache();
    const liveTop = 400 * ROW_HEIGHT;
    const farAbove = liveTop - 30 * VIEW_HEIGHT;
    const first = reply(1);
    expect(contentRow(draw(cache, rowsWith(first), farAbove)[0]!)).toBe(first);
    // Tokens stream while the reader holds about 24,000 px above: the content keeps its first row,
    // so its memo holds and the markdown is not parsed or drawn again per token.
    for (let version = 2; version <= 20; version += 1)
      expect(contentRow(draw(cache, rowsWith(reply(version)), farAbove)[0]!)).toBe(first);
    // The reader scrolls back within reach: the content draws the newest reply before it is in view.
    const latest = reply(21);
    const near = liveTop - VIEW_HEIGHT * HELD_CONTENT_VIEWS;
    expect(contentRow(draw(cache, rowsWith(latest), near)[0]!)).toBe(latest);
    // And a reader looking at it sees every token.
    const next = reply(22);
    expect(contentRow(draw(cache, rowsWith(next), liveTop)[0]!)).toBe(next);
  });

  test("coming back into reach with no new token still draws the newest reply", () => {
    const cache = new RowFrameCache();
    const liveTop = 400 * ROW_HEIGHT;
    draw(cache, rowsWith(reply(1)), liveTop - 30 * VIEW_HEIGHT);
    const rows = rowsWith(reply(2));
    draw(cache, rows, liveTop - 30 * VIEW_HEIGHT);
    // Same rows, new offset: the frame is drawn again with the row it holds now.
    expect(contentRow(draw(cache, rows, liveTop)[0]!)).toBe(rows[400]!);
  });
});

describe("holdsDrawnContent", () => {
  test("holds rows more than the margin above or below the view, and none in a followed view", () => {
    expect(holdsDrawnContent(10_000, 100, 0, 800)).toBe(true);
    expect(holdsDrawnContent(0, 100, 10_000, 800)).toBe(true);
    expect(holdsDrawnContent(800 + 800 * HELD_CONTENT_VIEWS - 1, 100, 0, 800)).toBe(false);
    expect(holdsDrawnContent(500, 100, 0, 800)).toBe(false);
    expect(holdsDrawnContent(10_000, 100, 0, 0)).toBe(false);
  });
});
