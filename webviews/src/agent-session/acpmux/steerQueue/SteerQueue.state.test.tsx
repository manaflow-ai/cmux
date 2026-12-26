import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { SteerQueue, type SteerActions } from "./SteerQueue";
import type { SteerItem } from "./model";
import { settleReact } from "../../../../test/support/domTeardown";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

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
    ResizeObserver: class {
      observe() {}
      disconnect() {}
    },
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

const item = (id: string, title: string, reason: SteerItem["reason"] = "running", running = true): SteerItem => ({
  sessionId: id,
  title,
  reason,
  running,
  at: 1_000,
});

const noopActions = (overrides: Partial<SteerActions> = {}): SteerActions => ({
  steer: async () => {},
  redirect: async () => {},
  stop: async () => {},
  fork: async () => {},
  open: async () => {},
  ...overrides,
});

test("actions.open resolving without unmounting clears sending lock so the field stays editable", async () => {
  const container = installDom();
  root = createRoot(container);
  let opens = 0;
  let resolveOpen!: () => void;
  const items = [item("s1", "Chat One", "ask", false)];
  const actions = noopActions({
    open: () => {
      opens += 1;
      return new Promise<void>((resolve) => {
        resolveOpen = resolve;
      });
    },
  });
  await act(async () => root!.render(<SteerQueue items={items} now={2_000} actions={actions} onClose={() => {}} />));
  const field = container.querySelector<HTMLInputElement>(".acpmux-steer-field")!;
  await act(async () => {
    field.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }));
  });
  expect(opens).toBe(1);
  expect(field.readOnly).toBe(true);

  await act(async () => {
    resolveOpen();
    await Promise.resolve();
  });
  expect(field.readOnly).toBe(false);

  // A second Enter must still work rather than being stuck behind step.state === "sending".
  await act(async () => {
    field.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }));
  });
  expect(opens).toBe(2);
});

test("advancing focus after an async steer uses the live item list instead of focusing a removed chat", async () => {
  const container = installDom();
  root = createRoot(container);
  let resolveSteer!: () => void;
  const steered: string[] = [];
  const s1 = item("s1", "First");
  const s2 = item("s2", "Second");
  const s3 = item("s3", "Third");
  const actions = noopActions({
    steer: (target) => {
      steered.push(target.sessionId);
      return new Promise<void>((resolve) => {
        resolveSteer = resolve;
      });
    },
  });
  await act(async () =>
    root!.render(<SteerQueue items={[s1, s2, s3]} now={2_000} actions={actions} onClose={() => {}} />),
  );
  const field = container.querySelector<HTMLInputElement>(".acpmux-steer-field")!;
  const setValue = Object.getOwnPropertyDescriptor(dom!.window.HTMLInputElement.prototype, "value")!.set!;
  await act(async () => {
    setValue.call(field, "check logs");
    field.dispatchEvent(new dom!.window.Event("input", { bubbles: true }));
  });
  await act(async () => {
    field.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }));
  });
  expect(steered).toEqual(["s1"]);

  // While s1's steer is in flight, s2 leaves the list (leaving [s1, s3]).
  await act(async () => root!.render(<SteerQueue items={[s1, s3]} now={2_000} actions={actions} onClose={() => {}} />));
  await act(async () => {
    resolveSteer();
    await Promise.resolve();
  });

  // Focus must advance to live s3, not removed s2.
  const selectedName = container.querySelector('[aria-selected="true"] .acpmux-steer-name')?.textContent;
  expect(selectedName).toBe("Third");
});

test("Escape clears typed text and stops propagation to parent handlers", async () => {
  const container = installDom();
  root = createRoot(container);
  let closed = 0;
  let bubbled = 0;
  await act(async () =>
    root!.render(
      // oxlint-disable-next-line jsx-a11y/no-static-element-interactions
      <div
        onKeyDown={() => {
          bubbled += 1;
        }}
      >
        <SteerQueue
          items={[item("s1", "First")]}
          now={2_000}
          actions={noopActions()}
          onClose={() => {
            closed += 1;
          }}
        />
      </div>,
    ),
  );
  const field = container.querySelector<HTMLInputElement>(".acpmux-steer-field")!;
  const setValue = Object.getOwnPropertyDescriptor(dom!.window.HTMLInputElement.prototype, "value")!.set!;
  await act(async () => {
    setValue.call(field, "draft");
    field.dispatchEvent(new dom!.window.Event("input", { bubbles: true }));
  });
  const esc = new dom!.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true });
  await act(async () => void field.dispatchEvent(esc));
  expect(field.value).toBe("");
  expect(closed).toBe(0);
  expect(bubbled).toBe(0);
  expect(esc.defaultPrevented).toBe(true);
});
