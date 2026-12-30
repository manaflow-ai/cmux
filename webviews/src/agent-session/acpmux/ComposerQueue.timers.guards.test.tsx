import { afterEach, describe, expect, jest, test } from "bun:test";
import { JSDOM } from "jsdom";
import { StrictMode, act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import { ComposerQueue } from "./ComposerQueue";
import type { QueueEdit } from "./model";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function deferred<T>() {
  let resolve!: (value: T) => void;
  const promise = new Promise<T>((res) => {
    resolve = res;
  });
  return { promise, resolve };
}

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  const win = dom.window;
  const raf = (cb: FrameRequestCallback) => setTimeout(() => cb(Date.now()), 0) as unknown as number;
  const caf = (id: number) => clearTimeout(id);
  for (const key of [
    "window",
    "document",
    "navigator",
    "Node",
    "HTMLElement",
    "Element",
    "KeyboardEvent",
    "getComputedStyle",
    "requestAnimationFrame",
    "cancelAnimationFrame",
    "IS_REACT_ACT_ENVIRONMENT",
  ]) {
    saved.set(key, scope[key]);
  }
  Object.assign(scope, {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    HTMLElement: win.HTMLElement,
    Element: win.Element,
    KeyboardEvent: win.KeyboardEvent,
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: raf,
    cancelAnimationFrame: caf,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  return win.document.getElementById("root")!;
}

afterEach(async () => {
  jest.useRealTimers();
  if (root) {
    await act(async () => {
      root?.unmount();
    });
  }
  root = undefined;
  await settleReact();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

const t = (key: string) => key;

describe("ComposerQueue refocus and focusNext timer lifecycle guards", () => {
  test("earlier move settlement does not clear a newer move's refocus target, and unmount cleans up timers", async () => {
    jest.useFakeTimers();
    const container = installDom();
    const move1 = deferred<boolean>();
    const move2 = deferred<boolean>();
    const moves: Array<[string, QueueEdit]> = [];
    const onChange = (id: string, edit: QueueEdit) => {
      moves.push([id, edit]);
      return moves.length === 1 ? move1.promise : move2.promise;
    };
    const onRemove = async () => true;
    const entries = [
      { id: "p-1", prompt: "first" },
      { id: "p-2", prompt: "second" },
      { id: "p-3", prompt: "third" },
    ];

    root = createRoot(container);
    await act(async () => {
      root!.render(
        <StrictMode>
          <ComposerQueue queue={entries} chat="c" t={t} onChange={onChange} onRemove={onRemove} />
        </StrictMode>,
      );
    });

    const row1 = container.querySelector<HTMLElement>('[data-prompt-id="p-1"]')!;
    expect(row1).toBeTruthy();

    // Trigger Move 1 (Alt+ArrowDown), then Move 2 (Alt+ArrowDown) before Move 1 settles.
    await act(async () => {
      row1.focus();
      row1.dispatchEvent(
        new window.KeyboardEvent("keydown", { key: "ArrowDown", altKey: true, bubbles: true, cancelable: true }),
      );
    });
    expect(moves.length).toBe(1);

    await act(async () => {
      row1.dispatchEvent(
        new window.KeyboardEvent("keydown", { key: "ArrowDown", altKey: true, bubbles: true, cancelable: true }),
      );
    });
    expect(moves.length).toBe(2);

    // Move 1 settles and 500ms passes while Move 2 is still pending: refocus must NOT be wiped.
    await act(async () => {
      move1.resolve(true);
      await Promise.resolve();
      jest.advanceTimersByTime(600);
    });

    // Simulate queue reordering after Move 2 while focus momentarily dropped to body: row p-1 must regain focus.
    const reordered = [entries[1]!, entries[2]!, entries[0]!];
    await act(async () => {
      (document.activeElement as HTMLElement | null)?.blur();
      root!.render(
        <StrictMode>
          <ComposerQueue queue={reordered} chat="c" t={t} onChange={onChange} onRemove={onRemove} />
        </StrictMode>,
      );
    });
    expect(document.activeElement?.getAttribute("data-prompt-id")).toBe("p-1");

    // Unmount while Move 2 is still in flight; resolving Move 2 afterward must not leak timers or throw.
    await act(async () => {
      root!.unmount();
    });
    root = undefined;
    await act(async () => {
      move2.resolve(true);
      await Promise.resolve();
      jest.advanceTimersByTime(1000);
    });
  });
});
