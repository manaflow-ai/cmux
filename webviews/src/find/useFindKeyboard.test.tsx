// l10n-allow-file: test fixture find labels, not shipped UI.
import { act, useRef } from "react";
import { afterEach, beforeEach, expect, test } from "bun:test";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../test/support/domTeardown";
import type { DiffViewerLabelResolver } from "../labels";
import { FindBar } from "./FindBar";
import type { DiffFindController } from "./useDiffFind";
import { useFindKeyboard, type FindKeyboardBridge } from "./useFindKeyboard";

let dom: JSDOM | undefined;
let root: Root | undefined;
let container: HTMLElement;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

beforeEach(() => {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  const replacements: Record<string, unknown> = {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  for (const key of Object.keys(replacements)) saved.set(key, scope[key]);
  Object.assign(scope, replacements);
  container = dom.window.document.getElementById("root")!;
  root = createRoot(container);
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

const label = ((key: string) =>
  ({
    findInDiff: "Find in diff",
    findPreviousMatch: "Previous match",
    findNextMatch: "Next match",
    findClose: "Close find",
    findCount: "{current} of {total}",
    findNoMatches: "No results",
  })[key] ?? key) as DiffViewerLabelResolver;

function Harness({ controller, onFindRequest }: { controller: DiffFindController; onFindRequest: () => void }) {
  const bridgeRef = useRef<FindKeyboardBridge>({ open: true, controller });
  bridgeRef.current = { open: true, controller };
  useFindKeyboard(onFindRequest, bridgeRef);
  return (
    <div id="viewer">
      <FindBar controller={controller} label={label} query="needle" requestToken={1} />
    </div>
  );
}

test("useFindKeyboard with FindBar ignores Ctrl+Cmd+G, Opt+Cmd+G, modified Escape, and IME keys", async () => {
  let requests = 0;
  let next = 0;
  let prev = 0;
  let closed = 0;
  const controller: DiffFindController = {
    matches: [],
    activeIndex: 0,
    activeMatch: null,
    setQuery: () => undefined,
    goToNext: () => {
      next += 1;
    },
    goToPrevious: () => {
      prev += 1;
    },
    closeFind: () => {
      closed += 1;
    },
    findBarRef: () => undefined,
  };

  await act(async () => {
    root!.render(<Harness controller={controller} onFindRequest={() => (requests += 1)} />);
  });

  const input = container.querySelector<HTMLInputElement>("#diff-find-input")!;
  const viewer = container.querySelector<HTMLElement>("#viewer")!;

  // Ctrl+Cmd+F / Opt+Cmd+F / Ctrl+Cmd+G / Opt+Cmd+G must be ignored.
  for (const init of [
    { key: "f", metaKey: true, ctrlKey: true },
    { key: "f", metaKey: true, altKey: true },
    { key: "g", metaKey: true, ctrlKey: true },
    { key: "g", metaKey: true, altKey: true },
    { key: "g", ctrlKey: true, altKey: true },
  ]) {
    const event = new dom!.window.KeyboardEvent("keydown", { bubbles: true, cancelable: true, ...init });
    await act(async () => {
      input.dispatchEvent(event);
    });
    expect(event.defaultPrevented).toBe(false);
  }
  expect(requests).toBe(0);
  expect(next).toBe(0);
  expect(prev).toBe(0);

  // Modified Escape and IME Escape from either the find input or viewer must not close Find.
  for (const target of [input, viewer]) {
    for (const mod of [{ metaKey: true }, { ctrlKey: true }, { altKey: true }, { shiftKey: true }] as const) {
      const event = new dom!.window.KeyboardEvent("keydown", {
        key: "Escape",
        bubbles: true,
        cancelable: true,
        ...mod,
      });
      await act(async () => {
        target.dispatchEvent(event);
      });
      expect(event.defaultPrevented).toBe(false);
    }
    const composing = new dom!.window.KeyboardEvent("keydown", {
      key: "Escape",
      bubbles: true,
      cancelable: true,
      isComposing: true,
    });
    Object.defineProperty(composing, "keyCode", { value: 229 });
    await act(async () => {
      target.dispatchEvent(composing);
    });
    expect(composing.defaultPrevented).toBe(false);
  }
  expect(closed).toBe(0);

  // Valid Cmd+G / Shift+Cmd+G step matches cleanly.
  await act(async () => {
    input.dispatchEvent(
      new dom!.window.KeyboardEvent("keydown", { key: "g", metaKey: true, bubbles: true, cancelable: true }),
    );
    input.dispatchEvent(
      new dom!.window.KeyboardEvent("keydown", {
        key: "g",
        metaKey: true,
        shiftKey: true,
        bubbles: true,
        cancelable: true,
      }),
    );
  });
  expect(next).toBe(1);
  expect(prev).toBe(1);

  // Plain Escape from input closes once (FindPill stops propagation so document listener does not double-close).
  await act(async () => {
    input.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true }));
  });
  expect(closed).toBe(1);

  // Plain Escape from #viewer closes Find via document listener.
  await act(async () => {
    viewer.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true }));
  });
  expect(closed).toBe(2);
});
