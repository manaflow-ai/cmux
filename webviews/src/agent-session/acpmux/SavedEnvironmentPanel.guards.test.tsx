// l10n-allow-file: test fixtures, not shipped UI.
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { UiProvider } from "../../ui/UiProvider";
import { SavedEnvironmentPanel } from "./SavedEnvironmentPanel";
import { settleReact } from "../../../test/support/domTeardown";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  const requestAnimationFrame = (callback: FrameRequestCallback) =>
    setTimeout(() => callback(Date.now()), 0) as unknown as number;
  const cancelAnimationFrame = (handle: number) => clearTimeout(handle);
  const next: Record<string, unknown> = {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    KeyboardEvent: dom.window.KeyboardEvent,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame,
    cancelAnimationFrame,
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

test("SavedEnvironmentPanel ignores IME/modified Escape, deduplicates same-tick saves, and recovers from sync throws", async () => {
  const container = installDom();
  let closes = 0;
  let saves = 0;
  let throwSync = true;
  let resolveSecond!: () => void;

  await act(async () => {
    root = createRoot(container);
    root.render(
      <UiProvider container={container}>
        <SavedEnvironmentPanel
          environment={{ id: "env-1", name: "Work", kind: "local", folder: "/tmp/work", updatedAt: 1 }}
          folders={[{ id: "/tmp/work", label: "work" }]}
          machines={[]}
          machineFolders={() => []}
          onSave={() => {
            saves += 1;
            if (throwSync) {
              throwSync = false;
              throw new Error("sync env save boom");
            }
            return new Promise<void>((resolve) => {
              resolveSecond = resolve;
            });
          }}
          onClose={() => {
            closes += 1;
          }}
        />
      </UiProvider>,
    );
  });

  const input = container.querySelector<HTMLInputElement>("input.acpmux-env-input")!;
  expect(input).not.toBeNull();

  // IME composing Escape and modified Escape must not close the panel.
  await act(async () => {
    input.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Escape", isComposing: true, bubbles: true }));
    const kc229 = new dom!.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true });
    Object.defineProperty(kc229, "keyCode", { value: 229 });
    input.dispatchEvent(kc229);
    input.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Escape", metaKey: true, bubbles: true }));
    input.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Escape", shiftKey: true, bubbles: true }));
    input.dispatchEvent(
      new dom!.window.KeyboardEvent("keydown", { key: "Enter", metaKey: true, isComposing: true, bubbles: true }),
    );
    input.dispatchEvent(
      new dom!.window.KeyboardEvent("keydown", { key: "Enter", metaKey: true, shiftKey: true, bubbles: true }),
    );
    input.dispatchEvent(
      new dom!.window.KeyboardEvent("keydown", { key: "Enter", ctrlKey: true, shiftKey: true, bubbles: true }),
    );
    input.dispatchEvent(
      new dom!.window.KeyboardEvent("keydown", { key: "Enter", metaKey: true, ctrlKey: true, bubbles: true }),
    );
  });
  expect(closes).toBe(0);
  expect(saves).toBe(0);

  // Sync throw on Cmd+Enter recovers cleanly (not stuck saving) and shows error.
  await act(async () => {
    input.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Enter", metaKey: true, bubbles: true }));
    await Promise.resolve();
  });
  expect(saves).toBe(1);
  expect(container.textContent).toContain("sync env save boom");

  // Same-tick double Cmd+Enter only calls onSave once.
  await act(async () => {
    input.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Enter", metaKey: true, bubbles: true }));
    input.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Enter", metaKey: true, bubbles: true }));
  });
  expect(saves).toBe(2);

  await act(async () => {
    resolveSecond();
    await Promise.resolve();
  });

  // Plain Escape closes the panel.
  await act(async () => {
    input.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
  });
  expect(closes).toBe(1);
});
