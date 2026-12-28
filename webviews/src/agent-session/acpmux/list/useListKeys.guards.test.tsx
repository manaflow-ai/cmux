import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../../test/support/domTeardown";
import type { AcpmuxRow } from "../model";
import { toLatestKey } from "../transcript/rowKeys";
import { useListKeys } from "./useListKeys";

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: Array<[string, boolean, unknown]> = [];
let root: Root | null = null;
let container: HTMLDivElement | null = null;

function keyEvent(key: string, init: KeyboardEventInit & { keyCode?: number } = {}) {
  const event = new window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true, ...init });
  if (init.keyCode !== undefined) {
    Object.defineProperty(event, "keyCode", { value: init.keyCode });
  }
  return event;
}

beforeAll(() => {
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
  const win = dom.window;
  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    Event: win.Event,
    KeyboardEvent: win.KeyboardEvent,
    getComputedStyle: win.getComputedStyle.bind(win),
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]]);
  Object.assign(scope, replacements);
});

afterEach(async () => {
  if (root) {
    await act(async () => {
      root?.unmount();
    });
    root = null;
  }
  container?.remove();
  container = null;
  await settleReact();
});

afterAll(() => {
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
  dom.window.close();
});

describe("toLatestKey and useListKeys keyboard guards", () => {
  test("toLatestKey accepts plain End and Cmd+ArrowDown; rejects IME, defaultPrevented, and extra modifiers", () => {
    expect(toLatestKey({ key: "End", metaKey: false, shiftKey: false })).toBe(true);
    expect(toLatestKey({ key: "ArrowDown", metaKey: true, shiftKey: false })).toBe(true);

    expect(toLatestKey({ key: "End", metaKey: true, shiftKey: false })).toBe(false);
    expect(toLatestKey({ key: "End", metaKey: false, ctrlKey: true, shiftKey: false })).toBe(false);
    expect(toLatestKey({ key: "End", metaKey: false, altKey: true, shiftKey: false })).toBe(false);
    expect(toLatestKey({ key: "End", metaKey: false, shiftKey: true })).toBe(false);
    expect(toLatestKey({ key: "ArrowDown", metaKey: true, altKey: true, shiftKey: false })).toBe(false);
    expect(toLatestKey({ key: "ArrowDown", metaKey: true, ctrlKey: true, shiftKey: false })).toBe(false);
    expect(toLatestKey({ key: "ArrowDown", metaKey: true, shiftKey: true })).toBe(false);
    expect(toLatestKey({ key: "End", metaKey: false, shiftKey: false, defaultPrevented: true })).toBe(false);
    expect(toLatestKey({ key: "End", metaKey: false, shiftKey: false, isComposing: true })).toBe(false);
    expect(toLatestKey({ key: "End", metaKey: false, shiftKey: false, keyCode: 229 })).toBe(false);
    expect(toLatestKey({ key: "ArrowDown", metaKey: true, shiftKey: false, nativeEvent: { isComposing: true } })).toBe(
      false,
    );
    expect(toLatestKey({ key: "ArrowDown", metaKey: true, shiftKey: false, nativeEvent: { keyCode: 229 } })).toBe(
      false,
    );
  });

  test("useListKeys ignores IME, defaultPrevented, and modified navigation/Escape/copy keys", async () => {
    const rows = [
      { id: "r1", kind: "user", text: "first" },
      { id: "r2", kind: "assistant", text: "second" },
      { id: "r3", kind: "assistant", text: "third" },
    ] as unknown as AcpmuxRow[];
    const nodes = new Map<string, HTMLElement>();
    let latestCalls = 0;
    let activeId: string | undefined;
    let selectedCount = 0;

    function Harness() {
      const keys = useListKeys(
        {
          node: (id) => nodes.get(id),
          scrollToRow: () => true,
        },
        {
          rows,
          sessionId: "sess-keys-1",
          window: { first: 0, last: 3 },
          toLatest: () => {
            latestCalls += 1;
          },
        },
      );
      activeId = keys.activeRowId;
      selectedCount = keys.selectedRows.size;
      return (
        <div>
          {rows.map((row, index) => (
            <button
              type="button"
              key={row.id}
              data-row-id={row.id}
              tabIndex={keys.tabStopId === row.id ? 0 : -1}
              ref={(el) => {
                if (el) nodes.set(row.id, el);
                else nodes.delete(row.id);
              }}
              onFocus={() => keys.onFocus(row.id)}
              onKeyDown={(e) => keys.onRowKeyDown(index, e)}
            >
              {row.id}
            </button>
          ))}
        </div>
      );
    }

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(<Harness />);
    });

    const row1 = nodes.get("r1")!;
    expect(activeId).toBe("r1");

    // Modified and IME ArrowDown / Home / End must not move active row or call toLatest
    await act(async () => {
      const prevented = keyEvent("ArrowDown");
      prevented.preventDefault();
      row1.dispatchEvent(prevented);
      row1.dispatchEvent(keyEvent("ArrowDown", { isComposing: true }));
      row1.dispatchEvent(keyEvent("ArrowDown", { keyCode: 229 }));
      row1.dispatchEvent(keyEvent("ArrowDown", { ctrlKey: true }));
      row1.dispatchEvent(keyEvent("ArrowDown", { altKey: true }));
      row1.dispatchEvent(keyEvent("ArrowDown", { metaKey: true, altKey: true }));
      row1.dispatchEvent(keyEvent("End", { metaKey: true }));
      row1.dispatchEvent(keyEvent("End", { ctrlKey: true }));
    });
    expect(activeId).toBe("r1");
    expect(latestCalls).toBe(0);

    // Shift+ArrowDown selects range r1..r2
    await act(async () => {
      row1.dispatchEvent(keyEvent("ArrowDown", { shiftKey: true }));
    });
    expect(activeId).toBe("r2");
    expect(selectedCount).toBe(2);

    const row2 = nodes.get("r2")!;
    // Modified / IME Escape must not clear the selected range; Cmd+Shift+C must not preventDefault
    let shiftCopyPrevented = false;
    let altCopyPrevented = false;
    await act(async () => {
      row2.dispatchEvent(keyEvent("Escape", { isComposing: true }));
      row2.dispatchEvent(keyEvent("Escape", { keyCode: 229 }));
      row2.dispatchEvent(keyEvent("Escape", { metaKey: true }));
      row2.dispatchEvent(keyEvent("Escape", { shiftKey: true }));
      const shiftCopy = keyEvent("c", { metaKey: true, shiftKey: true });
      row2.dispatchEvent(shiftCopy);
      shiftCopyPrevented = shiftCopy.defaultPrevented;
      const altCopy = keyEvent("c", { metaKey: true, altKey: true });
      row2.dispatchEvent(altCopy);
      altCopyPrevented = altCopy.defaultPrevented;
    });
    expect(selectedCount).toBe(2);
    expect(shiftCopyPrevented).toBe(false);
    expect(altCopyPrevented).toBe(false);

    // Plain Escape clears the range
    await act(async () => {
      row2.dispatchEvent(keyEvent("Escape"));
    });
    expect(selectedCount).toBe(0);

    // Plain End calls toLatest and moves focus to r3
    await act(async () => {
      row2.dispatchEvent(keyEvent("End"));
    });
    expect(latestCalls).toBe(1);
    expect(activeId).toBe("r3");
  });
});
