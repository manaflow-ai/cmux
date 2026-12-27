import { afterAll, afterEach, expect, test } from "bun:test";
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
const { UiProvider } = await import("../src/ui/UiProvider");
const { SubagentForkChips } = await import("../src/agent-session/acpmux/subagents/SubagentForkChips");

let root: ReturnType<typeof createRoot> | null = null;
let container: HTMLDivElement | null = null;

afterEach(async () => {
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

const SUBAGENT_A = {
  model: "Claude Sonnet",
  modelTip: "Subagent A model",
  follows: false,
  mode: { id: "plan", name: "Plan" },
  modeTip: "Subagent A mode",
  forkModels: [
    { id: "claude-opus", name: "Claude Opus" },
    { id: "claude-haiku", name: "Claude Haiku" },
  ],
  forkModes: [{ id: "default", name: "Default" }],
};

const SUBAGENT_B = {
  model: "Codex o3",
  modelTip: "Subagent B model",
  follows: false,
  mode: { id: "auto", name: "Auto" },
  modeTip: "Subagent B mode",
  forkModels: [{ id: "gpt-5", name: "GPT-5" }],
  forkModes: [{ id: "full-auto", name: "Full Auto" }],
};

test("TakeOver resets radio selections when menu closes and drops stale model/mode ids when switching subagents", async () => {
  const forks: { model?: string; mode?: string }[] = [];
  container = document.createElement("div");
  document.body.append(container);
  root = createRoot(container);

  await act(async () => {
    root!.render(
      <UiProvider container={container}>
        <SubagentForkChips facts={SUBAGENT_A} look="takeover" onFork={(target) => forks.push(target)} />
      </UiProvider>,
    );
  });

  // Open TakeOver menu for Subagent A and pick Claude Opus + Default mode.
  const trigger = () => container!.querySelector<HTMLButtonElement>(".acpmux-picker-button")!;
  await act(async () => {
    trigger().click();
  });
  const opusItem = () =>
    [...document.querySelectorAll<HTMLElement>("[role='menuitemradio']")].find((el) =>
      el.textContent?.includes("Claude Opus"),
    );
  expect(opusItem()).toBeDefined();
  await act(async () => {
    opusItem()!.click();
  });

  // Switch subagent facts to Subagent B (which has GPT-5 / Full Auto, NOT Claude Opus) while open.
  await act(async () => {
    root!.render(
      <UiProvider container={container}>
        <SubagentForkChips facts={SUBAGENT_B} look="takeover" onFork={(target) => forks.push(target)} />
      </UiProvider>,
    );
  });

  // Click Start without selecting a new model: must NOT send stale "claude-opus" from Subagent A!
  const startItem = () =>
    [...document.querySelectorAll<HTMLElement>("[role='menuitem']")].find((el) =>
      el.textContent?.toLowerCase().includes("fork"),
    );
  expect(startItem()).toBeDefined();
  await act(async () => {
    startItem()!.click();
  });
  expect(forks).toEqual([{}]);

  // Reopen TakeOver on Subagent B, pick GPT-5, cancel with Escape, reopen and click Start -> must be empty `{}`.
  await act(async () => {
    trigger().click();
  });
  const gpt5Item = [...document.querySelectorAll<HTMLElement>("[role='menuitemradio']")].find((el) =>
    el.textContent?.includes("GPT-5"),
  );
  expect(gpt5Item).toBeDefined();
  await act(async () => {
    gpt5Item!.click();
  });
  await act(async () => {
    document.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true }));
  });
  await act(async () => {
    trigger().click();
  });
  await act(async () => {
    startItem()!.click();
  });
  expect(forks).toEqual([{}, {}]);
});
