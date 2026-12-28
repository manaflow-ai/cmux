import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../../test/support/domTeardown";
import type { AcpmuxBackgroundTask } from "../model";
import { SubagentNavContext } from "../subagents/subagentGroupModel";
import { BackgroundTaskNote } from "./BackgroundTaskNote";
import { resetTranscriptDisclosure } from "./transcriptDisclosureModel";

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
    navigator: win.navigator,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    Event: win.Event,
    KeyboardEvent: win.KeyboardEvent,
    localStorage: win.localStorage,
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
  resetTranscriptDisclosure();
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

describe("BackgroundTaskNote owner link keyboard guards", () => {
  test("ignores IME, defaultPrevented, and modified Enter/Space; opens subagent on plain Enter/Space", async () => {
    const opened: Array<string | undefined> = [];
    const task: AcpmuxBackgroundTask = {
      toolCallId: "tc-1",
      command: "bun test",
      state: "completed",
      exitCode: 0,
      ownerId: "sub-1",
      ownerTitle: "Test Worker",
    };

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(
        <SubagentNavContext.Provider value={(id) => opened.push(id)}>
          <BackgroundTaskNote task={task} />
        </SubagentNavContext.Provider>,
      );
    });

    const link = container.querySelector<HTMLElement>('[data-deeplink="#subagent:sub-1"]');
    expect(link).toBeTruthy();

    await act(async () => {
      link!.dispatchEvent(keyEvent("Enter", { isComposing: true }));
      link!.dispatchEvent(keyEvent("Enter", { keyCode: 229 }));
      link!.dispatchEvent(keyEvent("Enter", { metaKey: true }));
      link!.dispatchEvent(keyEvent("Enter", { shiftKey: true }));
      link!.dispatchEvent(keyEvent(" ", { ctrlKey: true }));
      link!.dispatchEvent(keyEvent(" ", { shiftKey: true }));
      const prevented = keyEvent("Enter");
      prevented.preventDefault();
      link!.dispatchEvent(prevented);
    });
    expect(opened).toEqual([]);

    await act(async () => {
      link!.dispatchEvent(keyEvent("Enter"));
      link!.dispatchEvent(keyEvent(" "));
    });
    expect(opened).toEqual(["sub-1", "sub-1"]);
  });
});
