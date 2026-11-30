// A popover or menu open on a page that another page covers (New Tab under the Harnesses page, kept
// mounted in `<Activity mode="hidden">`) portals out of the hidden page, so it stayed drawn over the
// covering page (Leo 2026-11-30: "the context menu didn't disappear when i went to the harnesses
// area thing"). It now disappears with its page and comes back closed.
import { afterEach, expect, test } from "bun:test";
import { Activity, act, useState } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../test/support/domTeardown";
import { importWithDom } from "../../test/support/importWithDom";

const { Popover } = await importWithDom(() => import("./Popover"));
const { Menu, MenuButton, MenuItem, MenuPopup } = await importWithDom(() => import("./Menu"));
const { SurfaceHidden } = await importWithDom(() => import("./surfaceHidden"));

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
const KEYS = [
  "window",
  "document",
  "navigator",
  "Node",
  "HTMLElement",
  "Element",
  "MouseEvent",
  "KeyboardEvent",
  "FocusEvent",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "IS_REACT_ACT_ENVIRONMENT",
];

function install(): Document {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", {
    url: "http://localhost/",
    pretendToBeVisual: true,
  });
  for (const key of KEYS) saved.set(key, scope[key]);
  const win = dom.window;
  Object.assign(scope, {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    HTMLElement: win.HTMLElement,
    Element: win.Element,
    MouseEvent: win.MouseEvent,
    KeyboardEvent: win.KeyboardEvent,
    FocusEvent: win.FocusEvent,
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: (callback: FrameRequestCallback) => setTimeout(() => callback(Date.now()), 0),
    cancelAnimationFrame: (handle: number) => clearTimeout(handle),
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  root = createRoot(win.document.getElementById("root")!);
  return win.document;
}

afterEach(async () => {
  if (root)
    await act(async () => {
      root!.unmount();
      await new Promise((resolve) => setTimeout(resolve, 0));
    });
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

// fixed-wait: gives the effects a render queued a tick to run before each read; no event marks them done.
const flush = () => act(async () => await new Promise((resolve) => setTimeout(resolve, 20)));

/// The pane's shape: New Tab in an Activity the Harnesses page hides, with `SurfaceHidden` beside it.
function Page({ covered, children }: { covered: boolean; children: React.ReactNode }) {
  return (
    <Activity mode={covered ? "hidden" : "visible"}>
      <SurfaceHidden value={covered}>
        <div id="page">{children}</div>
      </SurfaceHidden>
    </Activity>
  );
}

test("an open popover on a page another covers disappears with it and comes back closed", async () => {
  const doc = install();
  const closes: boolean[] = [];
  let setCovered: (covered: boolean) => void = () => {};
  function Harness() {
    const [covered, cover] = useState(false);
    const [open, setOpen] = useState(true);
    setCovered = cover;
    return (
      <Page covered={covered}>
        <span id="chip">chip</span>
        <Popover
          open={open}
          onOpenChange={(next) => {
            closes.push(next);
            setOpen(next);
          }}
          anchor={{ getBoundingClientRect: () => doc.getElementById("chip")!.getBoundingClientRect() }}
          label="Models"
        >
          <div id="menu-body">Antigravity not installed</div>
        </Popover>
      </Page>
    );
  }
  await act(async () => root!.render(<Harness />));
  await flush();
  expect(doc.getElementById("menu-body") !== null).toBe(true);

  // Install… opens the Harnesses page: the page hides, and so does its popover.
  await act(async () => setCovered(true));
  await flush();
  expect(doc.getElementById("menu-body") !== null).toBe(false);

  // Back on New Tab, the menu stays closed: the popover reported its close.
  await act(async () => setCovered(false));
  await flush();
  expect(closes).toEqual([false]);
  expect(doc.getElementById("menu-body") !== null).toBe(false);
});

test("an open menu on a page another covers disappears with it and comes back closed", async () => {
  const doc = install();
  let setCovered: (covered: boolean) => void = () => {};
  let menuOpen = true;
  function Harness() {
    const [covered, cover] = useState(false);
    const [open, setOpen] = useState(true);
    setCovered = cover;
    menuOpen = open;
    return (
      <Page covered={covered}>
        <Menu open={open} onOpenChange={setOpen}>
          <MenuButton>More</MenuButton>
          <MenuPopup>
            <MenuItem onSelect={() => {}}>
              <span id="menu-row">Install…</span>
            </MenuItem>
          </MenuPopup>
        </Menu>
      </Page>
    );
  }
  await act(async () => root!.render(<Harness />));
  await flush();
  expect(doc.getElementById("menu-row") !== null).toBe(true);

  await act(async () => setCovered(true));
  await flush();
  expect(doc.getElementById("menu-row") !== null).toBe(false);

  await act(async () => setCovered(false));
  await flush();
  expect(menuOpen).toBe(false);
  expect(doc.getElementById("menu-row") !== null).toBe(false);
});
