// A mounted chat row that grows with no size report (TanStack drops a row's ResizeObserver report in
// some scroll states, and the observer says nothing again while the row's box stays as it is) kept
// its early height: the rows after it drew over its text. The row size guard
// (list/useRowSizeGuard.ts) reads the mounted rows after a commit and gives such a row the height
// the page drew.
import { afterAll, beforeAll, expect, spyOn, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, useImperativeHandle, useRef, type Ref } from "react";
import type { Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";
import { useRowSizeGuard } from "../src/agent-session/acpmux/list/useRowSizeGuard";
import { useChatVirtualizer, type ChatVirtualizerHandle } from "../src/ui/useChatVirtualizer";

const scope = globalThis as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "navigator",
  "IS_REACT_ACT_ENVIRONMENT",
  "HTMLElement",
  "Element",
  "Node",
  "Event",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
let dom: JSDOM;
let root: Root | undefined;

beforeAll(() => {
  dom = new JSDOM("<!doctype html><div id=root></div>", { pretendToBeVisual: true, url: "https://cmux.test/" });
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    IS_REACT_ACT_ENVIRONMENT: true,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    Node: dom.window.Node,
    Event: dom.window.Event,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
    cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  });
});

afterAll(async () => {
  act(() => root?.unmount());
  root = undefined;
  await teardownDom(saved, { window: dom.window });
});

const ESTIMATE = 60;
/// What the page draws. The reply's first paragraph is 74 high; its list then takes it to 360.
const drawn = [74, 48, 48];
/// The gap the transcript places under each row: part of a row's cached size, not of its box.
const gaps = [16, 16, 0];

type Probe = { handle: ChatVirtualizerHandle; scroller: HTMLDivElement | null; rows: HTMLElement[] };

function Harness({ probe }: { probe: Ref<Probe> }) {
  const scroller = useRef<HTMLDivElement>(null);
  const thread = useRef<HTMLDivElement>(null);
  const rows = useRef<HTMLElement[]>([]);
  const handle = useChatVirtualizer({
    count: drawn.length,
    getScrollElement: () => scroller.current,
    estimateSize: () => ESTIMATE,
    getItemKey: (index) => `row-${index}`,
    measureElement: (element) => {
      const index = Number(element.getAttribute("data-index"));
      return (drawn[index] ?? ESTIMATE) + (gaps[index] ?? 0);
    },
    followOnAppend: false,
    scrollEndThreshold: -1,
    overscan: 2,
    paddingStart: 0,
    paddingEnd: 0,
    initialRect: { width: 600, height: 400 },
  });
  useRowSizeGuard(handle.api, thread, false, (node) => drawn[Number(node.getAttribute("data-index"))]);
  useImperativeHandle(probe, () => ({ handle, scroller: scroller.current, rows: rows.current }));
  return (
    <div ref={scroller} style={{ height: 400, overflow: "auto" }}>
      <div ref={thread}>
        {drawn.map((_, index) => (
          <article
            key={index}
            className="acpmux-row acpmux-assistant"
            data-index={index}
            ref={(node) => {
              if (node) rows.current[index] = node;
            }}
          />
        ))}
      </div>
    </div>
  );
}

/// `count` drawn frames, each with the task after it (the guard reads there).
const frames = (count: number) =>
  act(async () => {
    for (let at = 0; at < count; at += 1) {
      await new Promise((done) => requestAnimationFrame(() => done(undefined)));
      await new Promise((done) => setTimeout(done, 0));
    }
  });

test("a mounted row that grew with no size report takes its drawn height, and the rows after it move down", async () => {
  const { createRoot } = await import("react-dom/client");
  const probe: { current: Probe | null } = { current: null };
  const warn = spyOn(console, "warn").mockImplementation(() => {});
  root = createRoot(document.getElementById("root")!);
  act(() => root!.render(<Harness probe={probe} />));
  const api = probe.current!.handle.api;
  act(() => {
    for (const row of probe.current!.rows) api.measureElement(row);
  });
  await frames(4);
  expect(api.getMeasurements()[0]!.size).toBe(90);
  expect(warn).not.toHaveBeenCalled();

  // The reply's list arrives. This DOM has no ResizeObserver, as when TanStack drops the report.
  drawn[0] = 360;
  act(() => root!.render(<Harness probe={probe} />));
  expect(api.getMeasurements()[0]!.size).toBe(90);
  await frames(4);

  const placed = api.getMeasurements();
  expect(placed[0]!.size).toBe(376);
  expect(placed[1]!.start).toBe(placed[0]!.end);
  expect(placed[2]!.start).toBe(placed[1]!.end);
  expect(warn).toHaveBeenCalledTimes(1);
  expect(String(warn.mock.calls[0]![0])).toBe("chat.row.stale kind=assistant index=0 cached=90.0 drawn=376.0");
  warn.mockRestore();
});

test("the guard leaves a row alone while the list scrolls and while its size still changes", async () => {
  const warn = spyOn(console, "warn").mockImplementation(() => {});
  const probe: { current: Probe | null } = { current: null };
  act(() => root!.render(<Harness probe={probe} />));
  const api = probe.current!.handle.api;
  await frames(4);
  const before = api.getMeasurements()[1]!.size;

  // A scroll: TanStack counts the list as scrolling for 150 ms after its last scroll event.
  act(() => {
    probe.current!.scroller!.scrollTop = 10;
    probe.current!.scroller!.dispatchEvent(new window.Event("scroll"));
  });
  drawn[1] = drawn[1]! + 100;
  act(() => root!.render(<Harness probe={probe} />));
  await frames(2);
  expect(api.getMeasurements()[1]!.size).toBe(before);

  // At rest the guard reads, and the row takes the size it holds.
  await act(async () => {
    await new Promise((done) => setTimeout(done, 250));
  });
  await frames(3);
  const rested = before + 100;
  expect(api.getMeasurements()[1]!.size).toBe(rested);

  // A size that differs on each read is one still changing: no resize.
  for (let at = 0; at < 3; at += 1) {
    drawn[1] += 10;
    act(() => root!.render(<Harness probe={probe} />));
    await frames(1);
    expect(api.getMeasurements()[1]!.size).toBe(rested);
  }
  // It holds for two reads: the row takes it.
  await frames(3);
  expect(api.getMeasurements()[1]!.size).toBe(rested + 30);
  expect(warn).toHaveBeenCalledTimes(2);
  warn.mockRestore();
});

test("a gap that changes under a row is not the guard's: the row keeps its cached size", async () => {
  const warn = spyOn(console, "warn").mockImplementation(() => {});
  const probe: { current: Probe | null } = { current: null };
  act(() => root!.render(<Harness probe={probe} />));
  const api = probe.current!.handle.api;
  await frames(4);
  const before = api.getMeasurements()[2]!.size;

  // The row after it arrives later and the gap under row 2 becomes 16, then 8: its box is the same.
  for (const gap of [16, 8]) {
    gaps[2] = gap;
    act(() => root!.render(<Harness probe={probe} />));
    await frames(4);
    expect(api.getMeasurements()[2]!.size).toBe(before);
  }
  expect(warn).not.toHaveBeenCalled();
  warn.mockRestore();
});
