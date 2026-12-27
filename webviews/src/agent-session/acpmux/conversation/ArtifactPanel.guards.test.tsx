// l10n-allow-file: test fixture artifacts, not shipped UI.
import { afterEach, beforeEach, expect, jest, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM, VirtualConsole } from "jsdom";
import { settleReact } from "../../../../test/support/domTeardown";
import { ArtifactPanel, type SaveDocument } from "./ArtifactPanel";
import { COPIED_MS } from "./copyButtonModel";

let dom: JSDOM | undefined;
let root: Root | undefined;
let container: HTMLElement;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

beforeEach(() => {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", {
    url: "http://localhost/",
    pretendToBeVisual: true,
    virtualConsole: new VirtualConsole(),
  });
  const replacements: Record<string, unknown> = {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    MutationObserver: dom.window.MutationObserver,
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
    cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
    addEventListener: dom.window.addEventListener.bind(dom.window),
    removeEventListener: dom.window.removeEventListener.bind(dom.window),
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  for (const key of Object.keys(replacements)) saved.set(key, scope[key]);
  Object.assign(scope, replacements);
  container = dom.window.document.getElementById("root")!;
  root = createRoot(container);
});

afterEach(async () => {
  jest.useRealTimers();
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

function button(label: string): HTMLButtonElement | undefined {
  return Array.from(container.querySelectorAll("button")).find(
    (el) => el.getAttribute("aria-label") === label || el.textContent?.trim() === label,
  );
}

test("ArtifactPanel ignores modified Escape keys and closes on plain Escape", () => {
  let closed = 0;
  act(() =>
    root!.render(
      <ArtifactPanel
        artifact={{ kind: "markdown", lang: "markdown", code: "# Notes" }}
        onClose={() => {
          closed += 1;
        }}
      />,
    ),
  );
  const panel = container.querySelector("aside")!;
  for (const mod of [{ metaKey: true }, { ctrlKey: true }, { altKey: true }, { shiftKey: true }] as const) {
    const event = new dom!.window.KeyboardEvent("keydown", {
      key: "Escape",
      bubbles: true,
      cancelable: true,
      ...mod,
    });
    act(() => void panel.dispatchEvent(event));
    expect(event.defaultPrevented).toBe(false);
  }
  expect(closed).toBe(0);

  const plain = new dom!.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true });
  act(() => void panel.dispatchEvent(plain));
  expect(plain.defaultPrevented).toBe(true);
  expect(closed).toBe(1);
});

test("ArtifactPanel Copy clears Copied on failure, resets timer on repeat copy, and drops stale version completions", async () => {
  jest.useFakeTimers();
  const pending: Array<{ text: string; resolve: () => void; reject: (err: Error) => void }> = [];
  Object.defineProperty(dom!.window.navigator, "clipboard", {
    configurable: true,
    value: {
      writeText: (text: string) =>
        new Promise<void>((resolve, reject) => {
          pending.push({ text, resolve, reject });
        }),
    },
  });
  const v1 = { kind: "markdown" as const, lang: "markdown", code: "# Version 1" };
  const v2 = { kind: "markdown" as const, lang: "markdown", code: "# Version 2" };
  act(() => root!.render(<ArtifactPanel artifact={v1} versions={[v1, v2]} onClose={() => {}} />));

  // Copy #1 succeeds -> Copied; at 1000ms Copy #2 succeeds -> resets the 1500ms timer.
  await act(async () => {
    button("Copy")!.click();
  });
  await act(async () => {
    pending[0]!.resolve();
    await Promise.resolve();
    await Promise.resolve();
    await Promise.resolve();
  });
  expect(button("Copied")).toBeDefined();

  await act(async () => {
    jest.advanceTimersByTime(1000);
  });
  await act(async () => {
    button("Copied")!.click();
  });
  await act(async () => {
    pending[1]!.resolve();
    await Promise.resolve();
    await Promise.resolve();
    await Promise.resolve();
  });
  await act(async () => {
    jest.advanceTimersByTime(1000);
  });
  expect(button("Copied")).toBeDefined();

  // Copy #3 fails -> clears stuck Copied state immediately.
  await act(async () => {
    button("Copied")!.click();
  });
  await act(async () => {
    pending[2]!.reject(new Error("clipboard denied"));
    await Promise.resolve();
    await Promise.resolve();
    await Promise.resolve();
  });
  expect(button("Copy")).toBeDefined();

  // Copy #4 starts on v1, user steps to v2, #4 resolves late -> v2 must not show Copied.
  await act(async () => {
    button("Copy")!.click();
  });
  await act(async () => {
    button("Next version")!.click();
  });
  await act(async () => {
    pending[3]!.resolve();
    await Promise.resolve();
    await Promise.resolve();
    await Promise.resolve();
  });
  expect(button("Copy")).toBeDefined();
  expect(button("Copied")).toBeUndefined();
});

test("ArtifactPanel Save deduplicates same-tick clicks and drops stale saves across version switches", async () => {
  jest.useFakeTimers();
  const pendingSaves: Array<{
    text: string;
    resolve: (outcome: "saved" | "cancelled" | "unavailable") => void;
  }> = [];
  const onSave: SaveDocument = (text) =>
    new Promise((resolve) => {
      pendingSaves.push({ text, resolve });
    });
  const copied: string[] = [];
  Object.defineProperty(dom!.window.navigator, "clipboard", {
    configurable: true,
    value: {
      writeText: async (text: string) => {
        copied.push(text);
      },
    },
  });
  const v1 = { kind: "markdown" as const, lang: "markdown", code: "# Version 1" };
  const v2 = { kind: "markdown" as const, lang: "markdown", code: "# Version 2" };
  act(() => root!.render(<ArtifactPanel artifact={v1} versions={[v1, v2]} onSave={onSave} onClose={() => {}} />));

  // Same-tick double click launches only one save request.
  const saveBtn = button("Save")!;
  await act(async () => {
    saveBtn.click();
    saveBtn.click();
  });
  expect(pendingSaves.length).toBe(1);

  // Stepping to v2 invalidates v1's in-flight save and lets v2 save immediately.
  await act(async () => {
    button("Next version")!.click();
  });
  await act(async () => {
    pendingSaves[0]!.resolve("unavailable");
    await Promise.resolve();
  });
  expect(copied).toEqual([]);
  expect(button("Save")).toBeDefined();

  await act(async () => {
    button("Save")!.click();
  });
  expect(pendingSaves.length).toBe(2);
  expect(pendingSaves[1]!.text).toBe("# Version 2");
  await act(async () => {
    pendingSaves[1]!.resolve("saved");
    await Promise.resolve();
    await Promise.resolve();
    await Promise.resolve();
  });
  expect(button("Saved")).toBeDefined();

  await act(async () => {
    jest.advanceTimersByTime(COPIED_MS);
  });
  expect(button("Save")).toBeDefined();
});
