// A menu no web control opens (the agent chat's "..." is a native button since #77412) keeps itself open
// while one of its submenus opens (Leo, 2026-12-14: "when i hover over them, the context menu
// disappears!!!"). Base UI registers a top-level menu's tree node through its trigger; without one, a
// submenu read as the menu's sibling and closed it (reason `sibling-open`). MenuAnchorTrigger gives the
// menu its node.
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { Menu, MenuAnchorTrigger, MenuItem, MenuPopup, Submenu } from "./Menu";
import { settleReact } from "../../test/support/domTeardown";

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

function render(node: React.ReactNode): Document {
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
  act(() => root!.render(node));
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

/** A few macrotasks inside act: Base UI opens a submenu on the next tasks. */
const settle = () =>
  act(async () => {
    for (let i = 0; i < 5; i++) await new Promise((resolve) => setTimeout(resolve, 0));
  });

const box = { x: 400, y: 0, left: 400, top: 0, width: 24, height: 24, right: 424, bottom: 24 };
const anchor = { getBoundingClientRect: () => ({ ...box, toJSON: () => box }) as DOMRect };

/** The "..." as the native button opens it: open, anchored at a rect, no MenuButton. */
function AnchoredMenu({ withTrigger, closed }: { withTrigger: boolean; closed: string[] }) {
  return (
    <Menu open onOpenChange={(open) => !open && closed.push("root")}>
      {withTrigger && <MenuAnchorTrigger />}
      <MenuPopup label="Chat actions" side="bottom" align="end" anchor={anchor} finalFocus={false}>
        <MenuItem onSelect={() => {}}>Fork</MenuItem>
        <Submenu label="Copy">
          <MenuItem onSelect={() => {}}>Copy Link</MenuItem>
        </Submenu>
      </MenuPopup>
    </Menu>
  );
}

function openCopyWithArrow(doc: Document) {
  const copy = Array.from(doc.querySelectorAll<HTMLElement>(".ui-submenu-trigger")).find((row) =>
    row.textContent?.includes("Copy"),
  )!;
  expect(copy).toBeTruthy();
  act(() => copy.focus());
  act(() => {
    copy.dispatchEvent(
      new dom!.window.KeyboardEvent("keydown", { key: "ArrowRight", bubbles: true, cancelable: true }),
    );
  });
}

const rowNamed = (doc: Document, text: string) =>
  Array.from(doc.querySelectorAll('[role="menuitem"]')).some((row) => row.textContent?.trim() === text);

test("an anchored menu with MenuAnchorTrigger stays open while its submenu opens", async () => {
  const closed: string[] = [];
  const doc = render(<AnchoredMenu withTrigger closed={closed} />);
  await settle();
  openCopyWithArrow(doc);
  await settle();
  expect(closed).toEqual([]);
  expect(rowNamed(doc, "Fork")).toBe(true);
  expect(rowNamed(doc, "Copy Link")).toBe(true);
});

test("without a trigger the same menu closes as the submenu's sibling (the bug MenuAnchorTrigger fixes)", async () => {
  const closed: string[] = [];
  const doc = render(<AnchoredMenu withTrigger={false} closed={closed} />);
  await settle();
  openCopyWithArrow(doc);
  await settle();
  expect(closed).toEqual(["root"]);
});
