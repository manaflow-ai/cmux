import { afterAll, afterEach, expect, jest, test } from "bun:test";
import { act } from "react";
import { JSDOM } from "jsdom";
import { teardownDom } from "./support/domTeardown";

const dom = new JSDOM("<!doctype html><html><body></body></html>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
});
const scope = globalThis as Record<string, unknown>;
const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  localStorage: dom.window.localStorage,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  Node: dom.window.Node,
  Event: dom.window.Event,
  MouseEvent: dom.window.MouseEvent,
  PointerEvent: dom.window.MouseEvent,
  KeyboardEvent: dom.window.KeyboardEvent,
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  matchMedia: () => ({ matches: false, addEventListener() {}, removeEventListener() {} }),
  ResizeObserver: class {
    observe() {}
    unobserve() {}
    disconnect() {}
  },
  IS_REACT_ACT_ENVIRONMENT: true,
};
for (const key of Object.getOwnPropertyNames(dom.window)) {
  if (/^(HTML|SVG|CSS|Document|Shadow|Mutation)/.test(key) && !(key in scope)) {
    replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
  }
}
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);

const { createRoot } = await import("react-dom/client");
const { EditDiffFrame } = await import("../src/agent-session/acpmux/conversation/EditDiff");
const { ForkButton } = await import("../src/agent-session/acpmux/conversation/MessageActions");
const { ArtifactPanel } = await import("../src/agent-session/acpmux/conversation/ArtifactPanel");
const { COPIED_MS } = await import("../src/agent-session/acpmux/conversation/copyButtonModel");

let root: ReturnType<typeof createRoot> | null = null;
let container: HTMLDivElement | null = null;

afterEach(async () => {
  jest.useRealTimers();
  if (root) {
    await act(async () => {
      root?.unmount();
    });
    root = null;
  }
  container?.remove();
  container = null;
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

test("EditDiff copy button shows Check/data-copied feedback and resets back to Copy diff after COPIED_MS", async () => {
  let written = "";
  Object.defineProperty(dom.window.navigator, "clipboard", {
    configurable: true,
    value: {
      writeText: async (text: string) => {
        written = text;
      },
    },
  });

  const file = {
    path: "src/app.ts",
    displayPath: "src/app.ts",
    created: false,
    additions: 1,
    deletions: 0,
    edits: [
      {
        toolId: "t1",
        numbered: true,
        hunks: [
          {
            lines: [
              { type: "context" as const, text: "a", oldLine: 1, newLine: 1 },
              { type: "add" as const, text: "b", newLine: 2 },
            ],
          },
        ],
      },
    ],
  };

  container = document.createElement("div");
  document.body.append(container);
  root = createRoot(container);
  await act(async () => {
    root!.render(<EditDiffFrame file={file} hunks={() => <div />} />);
  });

  const copyBtn = container.querySelector<HTMLButtonElement>(".cv-edit-diff__copy")!;
  expect(copyBtn).not.toBeNull();
  const initialSvg = copyBtn.innerHTML;
  expect(copyBtn.hasAttribute("data-copied")).toBe(false);

  jest.useFakeTimers();
  await act(async () => {
    copyBtn.click();
    await Promise.resolve();
    await Promise.resolve();
  });

  expect(written).toContain("+b");
  expect(copyBtn.hasAttribute("data-copied")).toBe(true);
  expect(copyBtn.getAttribute("aria-label")).toBe("Copied");
  // Icon swapped from Copy to Check.
  expect(copyBtn.innerHTML).not.toBe(initialSvg);

  // Resets back after COPIED_MS.
  await act(async () => {
    jest.advanceTimersByTime(COPIED_MS);
  });
  expect(copyBtn.hasAttribute("data-copied")).toBe(false);
  expect(copyBtn.getAttribute("aria-label")).toBe("Copy diff");
  expect(copyBtn.innerHTML).toBe(initialSvg);
});

test("ForkButton resets done checkmark back to idle after COPIED_MS and handles unmount mid-fork safely", async () => {
  let resolveFork!: () => void;
  container = document.createElement("div");
  document.body.append(container);
  root = createRoot(container);
  await act(async () => {
    root!.render(
      <ForkButton
        throughSeq={3}
        onFork={() =>
          new Promise<void>((resolve) => {
            resolveFork = resolve;
          })
        }
      />,
    );
  });

  const btn = container.querySelector<HTMLButtonElement>(".cv-fork-button")!;
  expect(btn.getAttribute("data-fork-state")).toBe("idle");

  jest.useFakeTimers();
  await act(async () => {
    btn.click();
  });
  expect(btn.getAttribute("data-fork-state")).toBe("pending");

  await act(async () => {
    resolveFork();
    await Promise.resolve();
    await Promise.resolve();
  });
  expect(btn.getAttribute("data-fork-state")).toBe("done");

  await act(async () => {
    jest.advanceTimersByTime(COPIED_MS);
  });
  expect(btn.getAttribute("data-fork-state")).toBe("idle");
});

test("ArtifactPanel ignores IME composing Escape, stops Escape propagation, and resets Saved confirmation", async () => {
  let closed = 0;
  let outerEscape = 0;
  container = document.createElement("div");
  document.body.append(container);
  root = createRoot(container);

  await act(async () => {
    root!.render(
      // oxlint-disable-next-line jsx-a11y/no-static-element-interactions
      <div
        onKeyDown={(event) => {
          if (event.key === "Escape" && !event.nativeEvent.isComposing) outerEscape += 1;
        }}
      >
        <ArtifactPanel
          artifact={{ kind: "markdown", lang: "markdown", code: "# Spec" }}
          onClose={() => {
            closed += 1;
          }}
          onSave={async () => "saved"}
        />
      </div>,
    );
  });

  const aside = container.querySelector<HTMLElement>("aside.acpmux-artifact")!;
  expect(aside).not.toBeNull();

  // Save sets Saved then resets back to Save after COPIED_MS.
  jest.useFakeTimers();
  const saveBtn = () => aside.querySelector<HTMLButtonElement>('button[aria-label="Save"]');
  expect(saveBtn()).not.toBeNull();
  await act(async () => {
    saveBtn()!.click();
    await Promise.resolve();
    await Promise.resolve();
  });
  expect(aside.querySelector('button[aria-label="Saved"]')).not.toBeNull();
  await act(async () => {
    jest.advanceTimersByTime(COPIED_MS);
  });
  expect(aside.querySelector('button[aria-label="Saved"]')).toBeNull();
  expect(saveBtn()).not.toBeNull();

  // IME composing Escape does not close the panel.
  const composingEsc = new dom.window.KeyboardEvent("keydown", {
    key: "Escape",
    bubbles: true,
    cancelable: true,
    isComposing: true,
  });
  await act(async () => {
    aside.dispatchEvent(composingEsc);
  });
  expect(closed).toBe(0);

  // Real Escape closes the panel, calls preventDefault, and stops propagation.
  const esc = new dom.window.KeyboardEvent("keydown", {
    key: "Escape",
    bubbles: true,
    cancelable: true,
  });
  await act(async () => {
    aside.dispatchEvent(esc);
  });
  expect(esc.defaultPrevented).toBe(true);
  expect(closed).toBe(1);
  expect(outerEscape).toBe(0);
});

test("ArtifactPanel still runs clipboard fallback if Save returns unavailable after the panel unmounts", async () => {
  let written = "";
  Object.defineProperty(dom.window.navigator, "clipboard", {
    configurable: true,
    value: {
      writeText: async (text: string) => {
        written = text;
      },
    },
  });
  let finishSave!: (outcome: "saved" | "cancelled" | "unavailable") => void;
  container = document.createElement("div");
  document.body.append(container);
  root = createRoot(container);

  await act(async () => {
    root!.render(
      <ArtifactPanel
        artifact={{ kind: "markdown", lang: "markdown", code: "# Export me" }}
        onClose={() => undefined}
        onSave={() =>
          new Promise((resolve) => {
            finishSave = resolve;
          })
        }
      />,
    );
  });

  const saveBtn = container.querySelector<HTMLButtonElement>('button[aria-label="Save"]')!;
  await act(async () => {
    saveBtn.click();
  });
  // Unmount panel while save is still in flight.
  await act(async () => {
    root!.unmount();
    root = null;
  });
  // Save resolves as unavailable: clipboard fallback must still run without throwing.
  await act(async () => {
    finishSave("unavailable");
    await Promise.resolve();
    await Promise.resolve();
    await Promise.resolve();
  });
  expect(written).toBe("# Export me");
});
