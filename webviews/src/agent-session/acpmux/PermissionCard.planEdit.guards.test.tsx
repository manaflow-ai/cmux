import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import type { AcpmuxPermission } from "./model";
import { PermissionCard } from "./PermissionCard";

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
    HTMLTextAreaElement: win.HTMLTextAreaElement,
    Event: win.Event,
    MouseEvent: win.MouseEvent,
    KeyboardEvent: win.KeyboardEvent,
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: () => 1,
    cancelAnimationFrame: () => {},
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

describe("PermissionCard plan editor Escape guards", () => {
  test("ignores IME, defaultPrevented, and modified Escape; closes plan editor on plain Escape", async () => {
    const permission: AcpmuxPermission = {
      permissionId: "perm-plan-1",
      toolCallId: "tc-1",
      title: "Approve plan",
      plan: "1. Audit code\n2. Ship tests",
      pending: true,
      options: [
        { id: "allow", name: "Approve", allow: true, kind: "allow_once" },
        { id: "deny", name: "Deny", allow: false, kind: "reject_once" },
      ],
    };

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);

    await act(async () => {
      root?.render(
        <PermissionCard
          permission={permission}
          onAnswer={() => {}}
          onApproveEditedPlan={async () => {}}
          shortcuts={false}
        />,
      );
    });

    const editBtn = Array.from(container.querySelectorAll<HTMLButtonElement>("button")).find((btn) =>
      btn.textContent?.toLowerCase().includes("edit"),
    );
    expect(editBtn).toBeDefined();
    await act(async () => {
      editBtn!.click();
    });

    const editor = container.querySelector<HTMLTextAreaElement>("textarea.acpmux-permission-plan-editor");
    expect(editor).not.toBeNull();

    await act(async () => {
      const prevented = keyEvent("Escape");
      prevented.preventDefault();
      editor!.dispatchEvent(prevented);
      editor!.dispatchEvent(keyEvent("Escape", { isComposing: true }));
      editor!.dispatchEvent(keyEvent("Escape", { keyCode: 229 }));
      editor!.dispatchEvent(keyEvent("Escape", { metaKey: true }));
      editor!.dispatchEvent(keyEvent("Escape", { ctrlKey: true }));
      editor!.dispatchEvent(keyEvent("Escape", { altKey: true }));
      editor!.dispatchEvent(keyEvent("Escape", { shiftKey: true }));
    });
    expect(container.querySelector("textarea.acpmux-permission-plan-editor")).not.toBeNull();

    const plainEsc = keyEvent("Escape");
    await act(async () => {
      editor!.dispatchEvent(plainEsc);
    });
    expect(plainEsc.defaultPrevented).toBe(true);
    expect(container.querySelector("textarea.acpmux-permission-plan-editor")).toBeNull();
  });
});
