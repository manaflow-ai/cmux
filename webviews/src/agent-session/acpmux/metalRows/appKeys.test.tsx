// l10n-allow-file: test fixtures.
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { afterEach, beforeEach, expect, test } from "bun:test";
import { teardownDom } from "../../../../test/support/domTeardown";
import { usePasteAnywhere } from "../composer/pasteAnywhere";
import { useComposerKeyboard } from "../composerFocus";
import { setNativeHost } from "../native";
import { useAppKeys, type AppKey } from "./appKeys";

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let root: Root;
let saved: [string, boolean, unknown][] = [];
let posts: Record<string, unknown>[] = [];
let heard: string[] = [];

const prompt = () => dom.window.document.querySelector("textarea")!;
const other = () => dom.window.document.querySelector("input")!;
const focus = () => {
  prompt().focus();
  return true;
};

function Chat() {
  useComposerKeyboard(focus);
  usePasteAnywhere(focus);
  useAppKeys();
  return (
    <main>
      <input aria-label="Rename" />
      <div className="acpmux-scroll">
        <p>Rake the beds.</p>
        <div className="acpmux-find">2 of 3</div>
      </div>
      <div className="acpmux-composer-box">
        <textarea aria-label="Prompt" />
      </div>
    </main>
  );
}

beforeEach(async () => {
  dom = new JSDOM('<!doctype html><html data-metal-transcript="solo"><body><section></section></body></html>', {
    pretendToBeVisual: true,
  });
  const window = dom.window as unknown as Record<string, unknown>;
  const globals: Record<string, unknown> = { window, document: window.document, IS_REACT_ACT_ENVIRONMENT: true };
  for (const name of [
    "navigator",
    "Node",
    "HTMLElement",
    "Element",
    "CustomEvent",
    "KeyboardEvent",
    "MutationObserver",
    "requestAnimationFrame",
    "cancelAnimationFrame",
  ])
    globals[name] = window[name];
  saved = Object.keys(globals).map((key) => [key, key in scope, scope[key]]);
  Object.assign(scope, globals);
  posts = [];
  heard = [];
  setNativeHost((method, params) => {
    if (method === "pane.metalRows") posts.push(params);
    return Promise.resolve({});
  });
  // The engine's editing commands, which jsdom does not have.
  dom.window.document.execCommand = (command, _ui, value) => {
    const field = dom.window.document.activeElement as HTMLTextAreaElement;
    if (command === "insertText") field.setRangeText(value!, field.selectionStart, field.selectionEnd, "end");
    if (command === "delete") field.setRangeText("", Math.max(0, field.selectionStart - 1), field.selectionEnd, "end");
    return true;
  };
  dom.window.addEventListener("keydown", (event) => heard.push(event.key));
  root = createRoot(dom.window.document.querySelector("section")!);
  await act(async () => root.render(<Chat />));
  // The prompt takes the keyboard as the page opens; the press in the app's transcript took it away.
  await act(async () => new Promise<void>((done) => dom.window.requestAnimationFrame(() => done())));
  prompt().blur();
});

afterEach(async () => {
  await act(async () => root.unmount());
  setNativeHost(undefined);
  await teardownDom(saved, { window: dom.window });
});

/** The app hands `key` over; whether the page answers that the prompt takes the keyboard. */
const press = (key: AppKey): boolean =>
  !dom.window.dispatchEvent(new dom.window.CustomEvent("cmux-metal-rows", { cancelable: true, detail: { key } }));

test("what is typed after a click in the app's transcript goes into the prompt, every letter in order", () => {
  const typed = ["H", "i", " ", "y", "e", "s"].map((key) => press({ key }));
  expect(prompt().value).toBe("Hi yes");
  expect(typed).toEqual(typed.map(() => true));
  expect(press({ key: "Backspace" })).toBe(true);
  expect(prompt().value).toBe("Hi ye");
});

test("a field that had the page's focus before the click does not take what is typed after it", () => {
  other().focus();
  press({ key: "a" });
  expect({ prompt: prompt().value, other: other().value }).toEqual({ prompt: "a", other: "" });
});

test("Tab and Cmd-V move to the prompt; Esc and the arrows are heard and leave the keyboard with the app", () => {
  for (const key of [{ key: "Tab" }, { key: "v", code: "KeyV", metaKey: true }]) {
    expect({ key, prompt: press(key) }).toEqual({ key, prompt: true });
    expect(dom.window.document.activeElement).toBe(prompt());
    prompt().blur();
  }
  heard = [];
  for (const key of ["Escape", "ArrowDown"]) expect({ key, prompt: press({ key }) }).toEqual({ key, prompt: false });
  expect(heard).toEqual(["Escape", "ArrowDown"]);
});

test("a Copy with nothing selected in the page is the app's transcript's, one of the prompt's words is not", async () => {
  const copy = () => prompt().dispatchEvent(new dom.window.Event("copy", { bubbles: true, cancelable: true }));
  prompt().value = "two words";
  prompt().focus();
  copy();
  expect(posts).toEqual([{ copy: true }]);
  prompt().setSelectionRange(0, 3);
  copy();
  expect(posts).toHaveLength(1);
});

test("a press in the page takes the app's selection away, one on a control that keeps it does not", () => {
  const down = () =>
    prompt().dispatchEvent(new dom.window.MouseEvent("mousedown", { bubbles: true, cancelable: true }));
  down();
  expect(posts).toEqual([{ pressed: true }]);
  prompt().addEventListener("mousedown", (event) => event.preventDefault());
  down();
  expect(posts).toHaveLength(1);
});

test("a drag that reaches the page's own transcript, unseen under the app's, selects none of its words", () => {
  const selects = (node: Node) =>
    node.dispatchEvent(new dom.window.Event("selectstart", { bubbles: true, cancelable: true }));
  const { document: page } = dom.window;
  expect(selects(page.querySelector("p")!.firstChild!)).toBe(false);
  expect(selects(page.querySelector(".acpmux-scroll")!)).toBe(false);
  expect(selects(page.querySelector(".acpmux-find")!.firstChild!)).toBe(true);
  expect(selects(prompt())).toBe(true);
});
