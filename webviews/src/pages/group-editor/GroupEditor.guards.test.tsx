import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import type { GroupEditorSession } from "./host";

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

const SESSION: GroupEditorSession = {
  sessionId: "sess-1",
  revision: 1,
  name: "Workspaces",
  colors: [{ id: "blue", label: "Blue", css: "#3b82f6", chosen: true, outlined: false }],
  custom: { chosen: false, hex: "#3b82f6" },
  sections: [],
  strings: {
    nameLabel: "Group name",
    namePlaceholder: "Name",
    customColor: "Custom color",
  },
} as unknown as GroupEditorSession;

beforeAll(() => {
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/", pretendToBeVisual: true });
  const win = dom.window;
  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    Event: win.Event,
    MouseEvent: win.MouseEvent,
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

describe("GroupEditorCard keyboard guards", () => {
  test("ignores IME (keyCode 229 / isComposing) and modified Escape & Enter; closes on plain Escape and plain Enter", async () => {
    const { GroupEditorCard } = await import("./GroupEditor");
    let closed = 0;
    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);

    await act(async () => {
      root?.render(
        <GroupEditorCard
          session={SESSION}
          layout="native"
          picked={undefined}
          nameRef={{ current: null }}
          cardRef={{ current: null }}
          onDraft={() => {}}
          onColor={() => {}}
          onCustomColor={() => {}}
          onItem={() => {}}
          onClose={() => {
            closed += 1;
          }}
        />,
      );
    });

    const input = container.querySelector("input.group-editor-name") as HTMLInputElement;
    expect(input).toBeTruthy();

    await act(async () => {
      input.dispatchEvent(keyEvent("Enter", { isComposing: true }));
      input.dispatchEvent(keyEvent("Enter", { keyCode: 229 }));
      input.dispatchEvent(keyEvent("Enter", { metaKey: true }));
      input.dispatchEvent(keyEvent("Enter", { ctrlKey: true }));
      input.dispatchEvent(keyEvent("Enter", { altKey: true }));
      input.dispatchEvent(keyEvent("Enter", { shiftKey: true }));

      document.dispatchEvent(keyEvent("Escape", { isComposing: true }));
      document.dispatchEvent(keyEvent("Escape", { keyCode: 229 }));
      document.dispatchEvent(keyEvent("Escape", { metaKey: true }));
      document.dispatchEvent(keyEvent("Escape", { ctrlKey: true }));
      document.dispatchEvent(keyEvent("Escape", { altKey: true }));
      document.dispatchEvent(keyEvent("Escape", { shiftKey: true }));
    });
    expect(closed).toBe(0);

    await act(async () => {
      input.dispatchEvent(keyEvent("Enter"));
    });
    expect(closed).toBe(1);

    await act(async () => {
      document.dispatchEvent(keyEvent("Escape"));
    });
    expect(closed).toBe(2);
  });
});
