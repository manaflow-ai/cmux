// The page's loading spinner never shows while the chat's saved copy is on screen (Leo, 2026-12-01: "the whole
// loading spinner or whatever just seems to pop up way too much, where you could instead just simply like not
// flicker the spinner like that. Just show what should be there."). It shows once the copy is gone and the
// page still has nothing, and as before after the host's beat when nothing was cached.
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../test/support/domTeardown";
import { SNAPSHOT_HOST_TAG } from "./chatSnapshot/shared";

const scope = globalThis as Record<string, unknown>;
const KEYS = [
  "window",
  "document",
  "navigator",
  "Node",
  "HTMLElement",
  "Element",
  "MutationObserver",
  "IS_REACT_ACT_ENVIRONMENT",
];
const saved = new Map<string, unknown>(KEYS.map((key) => [key, scope[key]]));
let root: Root | undefined;
let dom: JSDOM | undefined;

afterEach(async () => {
  act(() => root?.unmount());
  root = undefined;
  await settleReact();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
});

async function mount(withCopy: boolean) {
  dom = new JSDOM("<!doctype html><body><div id=root></div></body>", { url: "http://localhost/" });
  const win = dom.window as unknown as Window & typeof globalThis;
  Object.assign(scope, {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    HTMLElement: win.HTMLElement,
    Element: win.Element,
    MutationObserver: win.MutationObserver,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  if (withCopy) win.document.body.append(win.document.createElement(SNAPSHOT_HOST_TAG));
  const { PaneLoadingMark } = await import("./PaneLoadingMark");
  root = createRoot(win.document.getElementById("root")!);
  act(() => root!.render(<PaneLoadingMark label="Loading" />));
  return win.document;
}

const spins = (doc: Document) => doc.querySelector(".acpmux-pane-loading")!.children.length > 0;
// timeout: past the mark's 600 ms beat, as the host's.
const pastBeat = () => act(() => new Promise<void>((resolve) => setTimeout(resolve, 700)));

test("no spinner while the saved copy shows, and one once it went with nothing drawn", async () => {
  const doc = await mount(true);
  await pastBeat();
  expect(spins(doc)).toBe(false);
  await act(async () => {
    doc.querySelector(SNAPSHOT_HOST_TAG)!.remove();
    await new Promise<void>((resolve) => setTimeout(resolve, 0));
  });
  expect(spins(doc)).toBe(true);
});

test("with nothing cached the spinner shows after the beat, as before", async () => {
  const doc = await mount(false);
  expect(spins(doc)).toBe(false);
  await pastBeat();
  expect(spins(doc)).toBe(true);
});
