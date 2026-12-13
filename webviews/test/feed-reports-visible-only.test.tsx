import { importWithDom } from "./support/importWithDom";
// The Inbox's Reports tab draws what is visible (the visible-only rule): a basket of 2,000 or 10,000
// reports mounts the same few rows, about one viewport plus overscan, not one row per report. Before,
// ReportsView mapped every report into a row. Leo, 2026-11-28: "we draw the visible area, right? ...
// there are so many places where I'm pretty sure we're just drawing the whole fucking list. And we
// need to be able to guard against that shit."
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import type { FeedReport } from "../src/pages/feed/types";
import { settleReact } from "./support/domTeardown";
import { installVirtualSizes } from "./support/virtualSizes";

const scope = globalThis as Record<string, unknown>;
const names = [
  "window",
  "document",
  "navigator",
  "HTMLElement",
  "Element",
  "Node",
  "Event",
  "MouseEvent",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "IS_REACT_ACT_ENVIRONMENT",
] as const;
const saved = names.map((name) => [name, scope[name]] as const);
let dom: JSDOM;
let root: Root | undefined;

/** The reports column is 600 px tall; a report row is 64 px. */
const PANE = 600;
const ROW = 64;
const sizes = (element: HTMLElement) =>
  element.classList.contains("feed-reports-list") ? PANE : element.classList.contains("feed-report-slot") ? ROW : 0;

beforeAll(() => {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", {
    url: "http://localhost/feed/",
    pretendToBeVisual: true,
  });
  const win = dom.window as unknown as Record<string, unknown>;
  for (const name of names) scope[name] = name === "window" ? dom.window : win[name];
  scope.IS_REACT_ACT_ENVIRONMENT = true;
  scope.getComputedStyle = dom.window.getComputedStyle.bind(dom.window);
  scope.requestAnimationFrame = (callback: FrameRequestCallback) =>
    setTimeout(() => callback(Date.now()), 0) as unknown as number;
  scope.cancelAnimationFrame = (handle: number) => clearTimeout(handle);
  const style = dom.window.document.createElement("style");
  style.textContent = ".feed-reports-list { overflow-y: auto; }";
  dom.window.document.head.append(style);
  installVirtualSizes(dom.window, sizes);
});

afterEach(() => {
  act(() => root?.unmount());
  root = undefined;
});

afterAll(async () => {
  await settleReact();
  dom.window.close();
  for (const [name, value] of saved) {
    if (value === undefined) delete scope[name];
    else scope[name] = value;
  }
});

const { createRoot } = await import("react-dom/client");
const { createStrings } = await importWithDom(() => import("../src/pages/shared/i18n"));
const table = (await import("../src/pages/feed/generated/strings.json")).default as Record<
  string,
  Record<string, string>
>;
const { MockFeedProvider, sampleFeed } = await importWithDom(() => import("../src/pages/feed/mockProvider"));
const { FeedStore } = await importWithDom(() => import("../src/pages/feed/store"));
const { ReportsView } = await importWithDom(() => import("../src/pages/feed/ReportsView"));

const reports = (n: number): FeedReport[] =>
  Array.from({ length: n }, (_, index) => ({
    id: `r${index}`,
    sender: `session-${index % 7}`,
    body: `report ${index}: the build is green and the PR is ready`,
    created_at: 1_764_000_000 + index,
  }));

async function mount(n: number) {
  const now = Date.now();
  const store = new FeedStore(new MockFeedProvider(sampleFeed(now), {}), "#/inbox", { clock: () => now });
  const strings = createStrings(table, ["en"]);
  const list = reports(n);
  const snap = { ...store.getSnapshot(), reports: list, reportsLoaded: true, reportSelection: list[0]!.id };
  const host = dom.window.document.getElementById("root")!;
  root = createRoot(host);
  await act(async () => root!.render(<ReportsView store={store} snap={snap} strings={strings} />));
  await act(async () => new Promise((resolve) => setTimeout(resolve, 0)));
  return { rows: host.querySelectorAll(".feed-report-row").length, nodes: host.querySelectorAll("*").length };
}

test("a basket of 2,000 and 10,000 reports mounts the same few rows, not one per report", async () => {
  const small = await mount(2_000);
  act(() => root?.unmount());
  root = undefined;
  const large = await mount(10_000);
  console.log(JSON.stringify({ small, large }));
  // The viewport's rows (600 / 64 ≈ 10) and the overscan (6) each side, not the basket.
  for (const run of [small, large]) {
    expect(run.rows).toBeGreaterThan(5);
    expect(run.rows).toBeLessThanOrEqual(Math.ceil(PANE / ROW) + 2 * 6 + 1);
  }
  expect(large.rows).toBe(small.rows);
  expect(Math.abs(large.nodes - small.nodes)).toBeLessThanOrEqual(small.nodes * 0.1);
});
