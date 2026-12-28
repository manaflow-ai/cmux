// l10n-allow-file: test fixtures, not shipped UI.
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import type { TaskGoal } from "./goal";
import { TaskGoalStrip, type GoalCommand } from "./TaskGoalStrip";
import { settleReact } from "../../../test/support/domTeardown";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  const next: Record<string, unknown> = {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    HTMLTextAreaElement: dom.window.HTMLTextAreaElement,
    Element: dom.window.Element,
    Event: dom.window.Event,
    KeyboardEvent: dom.window.KeyboardEvent,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  for (const key of Object.keys(next)) if (!saved.has(key)) saved.set(key, scope[key]);
  Object.assign(scope, next);
  return dom.window.document.getElementById("root")!;
}

afterEach(async () => {
  if (root) await act(async () => root!.unmount());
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

const GOAL: TaskGoal = {
  status: "active",
  objective: "Ship release notes",
  provider: "codex",
};

test("TaskGoalStrip guards IME/modified editor keys, deduplicates same-tick commands, and stops Enter propagation", async () => {
  const container = installDom();
  const calls: Array<{ action: GoalCommand; objective?: string }> = [];
  const resolvers: Array<() => void> = [];
  const parentKeys: string[] = [];

  await act(async () => {
    root = createRoot(container);
    root.render(
      <div role="presentation" onKeyDown={(event) => parentKeys.push(event.key)}>
        <TaskGoalStrip
          goal={GOAL}
          command={(action, objective) => {
            calls.push({ action, objective });
            return new Promise<void>((resolve) => {
              resolvers.push(resolve);
            });
          }}
        />
      </div>,
    );
  });

  // Open edit mode.
  const editButton = container.querySelector<HTMLButtonElement>(
    ".acpmux-goal-actions button[aria-label*='Edit'], .acpmux-goal-actions button",
  )!;
  const allActionButtons = Array.from(container.querySelectorAll<HTMLButtonElement>(".acpmux-goal-actions button"));
  const editBtn = allActionButtons.find((b) => /edit/i.test(b.getAttribute("aria-label") ?? "")) ?? editButton;
  await act(async () => {
    editBtn.click();
  });

  const field = container.querySelector<HTMLTextAreaElement>("textarea.acpmux-goal-field")!;
  expect(field).not.toBeNull();
  await act(async () => {
    const setter = Object.getOwnPropertyDescriptor(dom!.window.HTMLTextAreaElement.prototype, "value")!.set!;
    setter.call(field, "Ship release notes v2");
    field.dispatchEvent(new dom!.window.Event("input", { bubbles: true }));
  });

  // IME composing Escape / keyCode 229 Enter / modified keys must not cancel or submit.
  await act(async () => {
    field.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Escape", isComposing: true, bubbles: true }));
    const kc229 = new dom!.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true });
    Object.defineProperty(kc229, "keyCode", { value: 229 });
    field.dispatchEvent(kc229);
    field.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Escape", metaKey: true, bubbles: true }));
    field.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Escape", shiftKey: true, bubbles: true }));
    field.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Enter", ctrlKey: true, bubbles: true }));
  });
  expect(container.querySelector("textarea.acpmux-goal-field")).not.toBeNull();
  expect(calls).toHaveLength(0);

  // Same-tick double Enter invokes command only once and stops propagation to ancestor.
  parentKeys.length = 0;
  await act(async () => {
    field.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }));
    field.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }));
  });
  expect(calls).toEqual([{ action: "edit", objective: "Ship release notes v2" }]);
  expect(parentKeys).toEqual([]);

  await act(async () => {
    resolvers[0]!();
    await Promise.resolve();
  });
  expect(container.querySelector("textarea.acpmux-goal-field")).toBeNull();
});
