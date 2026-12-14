import { afterEach, expect, jest, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../../test/support/domTeardown";

const scope = globalThis as Record<string, unknown>;
const globals = ["window", "document", "navigator", "Node", "HTMLElement", "Element", "MutationObserver"];
const saved = new Map<string, unknown>(globals.map((key) => [key, scope[key]]));
let dom: JSDOM | undefined;
let root: Root | undefined;

afterEach(async () => {
  jest.useRealTimers();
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

test("shows localized loading and loaded cues, then clears the loaded cue", async () => {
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
  });
  win.document.documentElement.dataset.chatLoad = "loading";
  (scope.__cmuxPaneStrings as Record<string, Record<string, string>> | undefined) ??= {
    en: { "chatLoad.loading": "Loading history…", "chatLoad.loaded": "Loaded" },
  };
  const { setPaneLanguage } = await import("../i18n");
  setPaneLanguage("en");
  const { ChatLoadCue } = await import("./ChatLoadCue");
  jest.useFakeTimers();
  root = createRoot(win.document.getElementById("root")!);
  await act(async () => {
    root!.render(<ChatLoadCue />);
    await Promise.resolve();
  });
  expect(win.document.querySelector(".acpmux-chat-load-cue")?.textContent).toBe("Loading history…");

  await act(async () => {
    win.document.documentElement.dataset.chatLoad = "loaded";
    await Promise.resolve();
  });
  expect(win.document.querySelector(".acpmux-chat-load-cue")?.textContent).toBe("Loaded");
  act(() => void jest.advanceTimersByTime(899));
  expect(win.document.querySelector(".acpmux-chat-load-cue")).not.toBeNull();
  act(() => void jest.advanceTimersByTime(1));
  expect(win.document.querySelector(".acpmux-chat-load-cue")).toBeNull();
});
