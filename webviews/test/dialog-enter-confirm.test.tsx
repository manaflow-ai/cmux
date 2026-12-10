import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, useRef } from "react";
import { createRoot, type Root } from "react-dom/client";
import { Dialog } from "../src/ui/Dialog";
import { DialogButton } from "../src/ui/DialogButton";
import { Sheet } from "../src/ui/Sheet";
import { FormDialog } from "../src/pages/home-channels/FormDialog";
import { settleReact } from "./support/domTeardown";

const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, { had: boolean; value: unknown }>();
let dom: JSDOM;
let host: HTMLElement;
let root: Root | undefined;

beforeAll(() => {
  dom = new JSDOM("<!doctype html><div id=root></div>", { pretendToBeVisual: true, url: "https://cmux.test/" });
  const replacements: Record<string, unknown> = {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    Element: dom.window.Element,
    HTMLElement: dom.window.HTMLElement,
    HTMLButtonElement: dom.window.HTMLButtonElement,
    HTMLInputElement: dom.window.HTMLInputElement,
    HTMLFormElement: dom.window.HTMLFormElement,
    Event: dom.window.Event,
    MouseEvent: dom.window.MouseEvent,
    KeyboardEvent: dom.window.KeyboardEvent,
    MutationObserver: dom.window.MutationObserver,
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: (fn: FrameRequestCallback) => setTimeout(() => fn(Date.now()), 0),
    cancelAnimationFrame: (id: number) => clearTimeout(id),
    matchMedia: () => ({ matches: false, addEventListener() {}, removeEventListener() {} }),
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  for (const [key, value] of Object.entries(replacements)) {
    saved.set(key, { had: key in scope, value: scope[key] });
    scope[key] = value;
  }
  host = dom.window.document.getElementById("root")!;
});

afterEach(async () => {
  await act(async () => root?.unmount());
  root = undefined;
  host.replaceChildren();
  dom.window.document.querySelectorAll(".ui-dialog, .ui-backdrop").forEach((node) => node.remove());
});

afterAll(async () => {
  await settleReact();
  dom.window.close();
  for (const [key, entry] of saved) {
    if (entry.had) scope[key] = entry.value;
    else delete scope[key];
  }
});

function fireEnter(target: Element, init: KeyboardEventInit = {}) {
  target.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true, ...init }));
}

test("Dialog confirms on Enter from body, checkbox, and Cmd+Enter in textarea without hijacking focused Cancel", async () => {
  let confirmed = 0;
  let cancelled = 0;
  function Harness() {
    const bodyRef = useRef<HTMLDivElement | null>(null);
    return (
      <Dialog open onOpenChange={() => undefined} label="Confirm" initialFocus={bodyRef}>
        <div ref={bodyRef} tabIndex={-1} data-testid="body">
          <input type="checkbox" data-testid="check" />
          <textarea data-testid="notes" />
        </div>
        <DialogButton dialogKey="escape" onClick={() => cancelled++}>
          Cancel
        </DialogButton>
        <DialogButton dialogKey="return" onClick={() => confirmed++}>
          Confirm
        </DialogButton>
      </Dialog>
    );
  }
  root = createRoot(host);
  await act(async () => root!.render(<Harness />));

  const body = dom.window.document.querySelector('[data-testid="body"]')!;
  const check = dom.window.document.querySelector('[data-testid="check"]')!;
  const notes = dom.window.document.querySelector('[data-testid="notes"]')!;
  const cancelBtn = dom.window.document.querySelector<HTMLButtonElement>('button[aria-keyshortcuts="Escape"]')!;

  await act(async () => fireEnter(body));
  expect(confirmed).toBe(1);

  await act(async () => fireEnter(check));
  expect(confirmed).toBe(2);

  // Plain Enter inside textarea does not submit; Cmd+Enter does.
  await act(async () => fireEnter(notes));
  expect(confirmed).toBe(2);
  await act(async () => fireEnter(notes, { metaKey: true }));
  expect(confirmed).toBe(3);

  // Focused Cancel button is not hijacked into Confirm.
  await act(async () => fireEnter(cancelBtn));
  expect(confirmed).toBe(3);
  expect(cancelled).toBe(0);
});

test("FormDialog without inputs focuses primary submit button instead of Cancel", async () => {
  let submitted = 0;
  let closed = 0;
  root = createRoot(host);
  await act(async () =>
    root!.render(
      <FormDialog
        title="Archive Chief?"
        onClose={() => closed++}
        onSubmit={() => submitted++}
        actions={
          <>
            <DialogButton dialogKey="escape" onClick={() => closed++}>
              Cancel
            </DialogButton>
            <DialogButton dialogKey="return" type="submit">
              Archive
            </DialogButton>
          </>
        }
      />,
    ),
  );
  await settleReact();
  // Base UI moves initial focus in a timer after the popup opens: let those timers run.
  for (let tick = 0; tick < 5; tick++) {
    await act(async () => {
      await new Promise((resolve) => setTimeout(resolve, 0));
    });
  }
  const submitBtn = dom.window.document.querySelector<HTMLButtonElement>('button[type="submit"]')!;
  expect(dom.window.document.activeElement === submitBtn).toBe(true);
  expect(closed).toBe(0);
  expect(submitted).toBe(0);
});

test("Sheet forwards Enter confirmation to primary DialogButton", async () => {
  let savedCount = 0;
  root = createRoot(host);
  await act(async () =>
    root!.render(
      <Sheet open onOpenChange={() => undefined} label="Edit">
        <div data-testid="sheet-body" tabIndex={-1}>
          Content
        </div>
        <DialogButton dialogKey="return" onClick={() => savedCount++}>
          Save
        </DialogButton>
      </Sheet>,
    ),
  );
  const body = dom.window.document.querySelector('[data-testid="sheet-body"]')!;
  await act(async () => fireEnter(body));
  expect(savedCount).toBe(1);
});

test("a disabled Return button makes Enter press nothing, never the next marked button", async () => {
  let saved = 0;
  let other = 0;
  root = createRoot(host);
  await act(async () =>
    root!.render(
      <Dialog open onOpenChange={() => undefined} label="Busy">
        <div data-testid="busy-body" tabIndex={-1}>
          Saving
        </div>
        <DialogButton dialogKey="return" disabled onClick={() => saved++}>
          Save
        </DialogButton>
        <button type="submit" onClick={() => other++}>
          Other
        </button>
      </Dialog>,
    ),
  );
  const body = dom.window.document.querySelector('[data-testid="busy-body"]')!;
  await act(async () => fireEnter(body));
  expect(saved).toBe(0);
  expect(other).toBe(0);
});
