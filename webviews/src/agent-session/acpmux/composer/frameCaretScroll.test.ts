// A typed key's caret scroll waits for the frame that draws the key (frameCaretScroll.ts), and that
// frame scrolls without a transaction: an empty `tr.scrollIntoView()` dispatch ran the key's whole
// pipeline a second time (every plugin's apply and appendTransaction, the plugin views, the field's
// update listener; goal typing-latency).
import { afterEach, beforeEach, expect, test } from "bun:test";
import type { EditorView } from "@milkdown/kit/prose/view";
import { frameCaretScroll } from "../../../chat/transcript/composer/frameCaretScroll";

let frames: FrameRequestCallback[] = [];
const saved = { raf: globalThis.requestAnimationFrame, caf: globalThis.cancelAnimationFrame };
beforeEach(() => {
  frames = [];
  globalThis.requestAnimationFrame = (callback) => frames.push(callback);
  globalThis.cancelAnimationFrame = () => {};
});
afterEach(() => {
  const g = globalThis as Record<string, unknown>;
  for (const [name, original] of [
    ["requestAnimationFrame", saved.raf],
    ["cancelAnimationFrame", saved.caf],
  ] as const)
    if (original) g[name] = original;
    else delete g[name];
});

const fakeView = (withScroll: boolean) => {
  const calls = { scrolls: 0, dispatches: 0, letThrough: [] as boolean[] };
  const plugin = frameCaretScroll();
  const ask = (view: EditorView) => plugin.props.handleScrollToSelection!.call(plugin, view) as boolean;
  const view = {
    isDestroyed: false,
    state: { selection: { empty: true }, tr: { scrollIntoView: () => ({}) } },
    dispatch: () => {
      calls.dispatches++;
    },
    ...(withScroll
      ? {
          scrollToSelection() {
            calls.scrolls++;
            // ProseMirror asks the handleScrollToSelection props again: this plugin lets it through.
            calls.letThrough.push(!ask(view));
          },
        }
      : {}),
  } as unknown as EditorView;
  return { calls, view, ask };
};

test("the key's scroll waits for the frame, which scrolls without a second transaction", () => {
  const { calls, view, ask } = fakeView(true);
  expect(ask(view)).toBe(true);
  expect(ask(view)).toBe(true);
  expect(frames.length).toBe(1);
  frames[0](0);
  expect(calls).toEqual({ scrolls: 1, dispatches: 0, letThrough: [true] });
});

test("a ProseMirror without scrollToSelection falls back to the scrolling dispatch", () => {
  const { calls, view, ask } = fakeView(false);
  ask(view);
  frames[0](0);
  expect(calls.dispatches).toBe(1);
});

test("a destroyed view scrolls nothing", () => {
  const { calls, view, ask } = fakeView(true);
  ask(view);
  (view as { isDestroyed: boolean }).isDestroyed = true;
  frames[0](0);
  expect(calls.scrolls + calls.dispatches).toBe(0);
});
