import { afterEach, beforeEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { newTabShownReport, useNewTabShownReport } from "./shownReport";
import { settleReact } from "../../../../test/support/domTeardown";

// cmux#74085: the app's New Tab omnibar row stayed over a chat sent from a New Tab page until the chat's session
// came back (a Cloud start, a slow harness). The page reports when it leaves its New Tab screen, and when a failed
// start gives the screen back, so the row follows what the page draws.

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

beforeEach(() => {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of ["window", "document", "IS_REACT_ACT_ENVIRONMENT"]) saved.set(key, scope[key]);
  Object.assign(scope, { window: dom.window, document: dom.window.document, IS_REACT_ACT_ENVIRONMENT: true });
  root = createRoot(dom.window.document.getElementById("root")!);
});

afterEach(async () => {
  act(() => root?.unmount());
  root = undefined;
  await settleReact();
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
  dom?.window.close();
  dom = undefined;
});

/// Renders the hook as App does: `showNewTab` and whether the page holds a New Tab context, render by render.
function mount(first: { showNewTab: boolean; hasNewTab: boolean }) {
  const posts: boolean[] = [];
  const post = (shown: boolean) => posts.push(shown);
  function Probe(props: { showNewTab: boolean; hasNewTab: boolean }) {
    useNewTabShownReport(props.showNewTab, props.hasNewTab, post);
    return null;
  }
  const render = (next: { showNewTab: boolean; hasNewTab: boolean }) => act(() => root!.render(<Probe {...next} />));
  render(first);
  return { posts, render };
}

test("a New Tab page that sends a chat says it left the screen, once, in the render that left it", () => {
  const page = mount({ showNewTab: true, hasNewTab: true });
  expect(page.posts).toEqual([]); // the app starts every page document on the New Tab screen
  // The Send: App.tsx `leaveNewTabForStart` drops the context and the chat view shows, before any session.
  page.render({ showNewTab: false, hasNewTab: false });
  expect(page.posts).toEqual([false]);
  page.render({ showNewTab: false, hasNewTab: false });
  expect(page.posts).toEqual([false]);
});

test("a failed start that gives the page back its New Tab screen brings the row back", () => {
  const page = mount({ showNewTab: true, hasNewTab: true });
  page.render({ showNewTab: false, hasNewTab: false });
  page.render({ showNewTab: true, hasNewTab: true }); // `returnToNewTab`
  expect(page.posts).toEqual([false, true]);
});

test("a plain chat's page, never a New Tab page, reports nothing", () => {
  const page = mount({ showNewTab: false, hasNewTab: false });
  page.render({ showNewTab: false, hasNewTab: false });
  expect(page.posts).toEqual([]);
});

test("a page whose New Tab host failed shows the chat view's error card, without the row", () => {
  // `showNewTab` stays false while the host errs, though the page holds its New Tab context.
  const page = mount({ showNewTab: false, hasNewTab: true });
  expect(page.posts).toEqual([false]);
});

test("the report rule", () => {
  expect(newTabShownReport(true, true, true)).toBeNull();
  expect(newTabShownReport(false, true, true)).toBe(false);
  expect(newTabShownReport(false, true, false)).toBeNull();
  expect(newTabShownReport(true, false, true)).toBe(true);
});
