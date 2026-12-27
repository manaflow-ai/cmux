import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../../test/support/domTeardown";
import type { NeedsYouAnswer, NeedsYouItem } from "../needsYou/model";
import type { IslandState } from "./model";
import { StatusIsland, type StatusIslandActions } from "./StatusIsland";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

class StubResizeObserver {
  observe() {}
  unobserve() {}
  disconnect() {}
}

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of [
    "window",
    "document",
    "navigator",
    "Node",
    "HTMLElement",
    "Element",
    "ResizeObserver",
    "IS_REACT_ACT_ENVIRONMENT",
  ])
    saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    ResizeObserver: StubResizeObserver,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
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

function makeAsk(id: string): NeedsYouItem {
  return {
    id,
    sessionId: `session-${id}`,
    permissionId: `perm-${id}`,
    kind: "approval",
    who: { name: `Chat ${id}`, chief: false },
    ask: `Run command ${id}`,
    detail: `echo ${id}`,
    answers: [
      { id: "allow", label: "Allow once", tone: "allow" },
      { id: "deny", label: "Deny", tone: "deny" },
    ],
  };
}

function makeState(item: NeedsYouItem): IslandState {
  return {
    running: 1,
    waiting: 1,
    attention: item,
    tone: "attention",
    focus: `ask:${item.id}`,
  };
}

function makeActions(answer: StatusIslandActions["answer"]): StatusIslandActions {
  return {
    answer,
    goTo: () => undefined,
    openSession: () => undefined,
  };
}

test("Escape ignores WebKit IME keyCode 229 and modified Escape chords while plain Escape collapses the island", async () => {
  const container = installDom();
  const state = makeState(makeAsk("a1"));
  await act(async () => {
    root = createRoot(container);
    root.render(<StatusIsland state={state} actions={makeActions(async () => undefined)} />);
  });
  const section = container.querySelector<HTMLElement>(".acpmux-status-island")!;
  expect(section.hasAttribute("data-expanded")).toBe(true);

  const dispatchEscape = (init: KeyboardEventInit, keyCode?: number) => {
    const event = new dom!.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true, ...init });
    if (keyCode !== undefined) Object.defineProperty(event, "keyCode", { value: keyCode });
    dom!.window.dispatchEvent(event);
    return event;
  };

  let imeEvent!: KeyboardEvent;
  await act(async () => {
    imeEvent = dispatchEscape({}, 229);
  });
  expect(imeEvent.defaultPrevented).toBe(false);
  expect(section.hasAttribute("data-expanded")).toBe(true);

  for (const mod of [{ metaKey: true }, { ctrlKey: true }, { altKey: true }]) {
    let modEvent!: KeyboardEvent;
    await act(async () => {
      modEvent = dispatchEscape(mod);
    });
    expect(modEvent.defaultPrevented).toBe(false);
    expect(section.hasAttribute("data-expanded")).toBe(true);
  }

  let plainEvent!: KeyboardEvent;
  await act(async () => {
    plainEvent = dispatchEscape({});
  });
  expect(plainEvent.defaultPrevented).toBe(true);
  expect(section.hasAttribute("data-expanded")).toBe(false);
});

test("same-tick double-click sends once and a synchronous throw unlocks actions and shows the error", async () => {
  const container = installDom();
  const item = makeAsk("a-sync");
  let calls = 0;
  let shouldThrow = true;
  let resolveSecond!: () => void;
  const actions = makeActions(() => {
    calls += 1;
    if (shouldThrow) {
      shouldThrow = false;
      throw new Error("sync boom");
    }
    return new Promise<void>((resolve) => {
      resolveSecond = resolve;
    });
  });

  await act(async () => {
    root = createRoot(container);
    root.render(<StatusIsland state={makeState(item)} actions={actions} />);
  });

  const allow = () => container.querySelector<HTMLButtonElement>('.acpmux-status-island__action[data-tone="allow"]')!;
  await act(async () => {
    allow().click();
  });
  await act(async () => {});
  expect(calls).toBe(1);
  expect(allow().disabled).toBe(false);
  expect(container.querySelector(".acpmux-status-island__error")).not.toBeNull();

  await act(async () => {
    allow().click();
    allow().click();
  });
  expect(calls).toBe(2);
  expect(allow().disabled).toBe(true);
  expect(container.querySelector(".acpmux-status-island__error")).toBeNull();

  await act(async () => {
    resolveSecond();
    await Promise.resolve();
  });
  expect(allow().disabled).toBe(false);
});

test("a late settlement from an earlier ask never clears the next ask's sending lock or shows an error on it", async () => {
  const container = installDom();
  const first = makeAsk("ask-1");
  const second = makeAsk("ask-2");
  const pending = new Map<string, { resolve: () => void; reject: (error: Error) => void }>();
  const actions = makeActions(
    (item: NeedsYouItem, _choice: NeedsYouAnswer) =>
      new Promise<void>((resolve, reject) => {
        pending.set(item.id, { resolve, reject });
      }),
  );

  await act(async () => {
    root = createRoot(container);
    root.render(<StatusIsland state={makeState(first)} actions={actions} />);
  });
  const allow = () => container.querySelector<HTMLButtonElement>('.acpmux-status-island__action[data-tone="allow"]')!;
  await act(async () => allow().click());
  expect(allow().disabled).toBe(true);

  await act(async () => {
    root!.render(<StatusIsland state={makeState(second)} actions={actions} />);
  });
  expect(allow().disabled).toBe(false);

  await act(async () => allow().click());
  expect(allow().disabled).toBe(true);

  // First ask rejects late while second ask is still in flight.
  await act(async () => {
    pending.get(first.id)!.reject(new Error("late failure"));
    await Promise.resolve();
  });
  expect(allow().disabled).toBe(true);
  expect(container.querySelector(".acpmux-status-island__error")).toBeNull();

  // Resolving the second ask clears its lock cleanly.
  await act(async () => {
    pending.get(second.id)!.resolve();
    await Promise.resolve();
  });
  expect(allow().disabled).toBe(false);
});
