// l10n-allow-file: test fixtures.
// A started chat keeps its AutoCloud on/off control (PlaceChip) in the composer's foot row.
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import type { ComponentType } from "react";
import { teardownDom } from "./support/domTeardown";

const scope = globalThis as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "navigator",
  "IS_REACT_ACT_ENVIRONMENT",
  "HTMLElement",
  "HTMLInputElement",
  "Element",
  "Node",
  "Text",
  "Range",
  "Selection",
  "ShadowRoot",
  "MouseEvent",
  "KeyboardEvent",
  "InputEvent",
  "customElements",
  "MutationObserver",
  "CSSStyleSheet",
  "DocumentFragment",
  "SVGElement",
  "HTMLTemplateElement",
  "localStorage",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "PointerEvent",
  "FocusEvent",
  "ResizeObserver",
] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
let dom: JSDOM;
let root: Root | undefined;
let host: HTMLElement;

beforeAll(() => {
  dom = new JSDOM("<!doctype html><div id=root></div>", {
    pretendToBeVisual: true,
    url: "https://cmux.test/",
  });
  const w = dom.window as unknown as Record<string, unknown>;
  Object.assign(scope, Object.fromEntries(keys.map((key) => [key, w[key]])), {
    IS_REACT_ACT_ENVIRONMENT: true,
    PointerEvent: w.PointerEvent ?? w.MouseEvent,
    ResizeObserver:
      w.ResizeObserver ??
      class {
        observe() {}
        unobserve() {}
        disconnect() {}
      },
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
    cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  });
  host = dom.window.document.getElementById("root")!;
});

afterEach(() => {
  act(() => root?.unmount());
  root = undefined;
  host.replaceChildren();
  dom.window.localStorage.clear();
  for (const popup of dom.window.document.querySelectorAll(
    ".acpmux-cols, .acpmux-quick-menu",
  ))
    popup.remove();
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

type Snapshot = import("../src/agent-session/acpmux/model").AcpmuxSnapshot;

function snapshot(turnCount: number): Snapshot {
  return {
    type: "snapshot",
    protocolVersion: 1,
    sessionId: "s1",
    rows: [],
    sessions: [],
    connection: "test",
    isWorking: false,
    queue: [],
    canLoadOlder: false,
    catalog: [],
    summary: {
      sessionId: "s1",
      harness: "claude",
      model: "opus",
      turnCount,
      configOptions: [],
    },
  } as unknown as Snapshot;
}

async function render(shot: Snapshot) {
  const { createRoot } = await import("react-dom/client");
  const { QueryClient, QueryClientProvider } =
    await import("@tanstack/react-query");
  const { Composer } = await import("../src/agent-session/acpmux/Composer");
  root ??= createRoot(host);
  await act(async () => {
    root!.render(
      <QueryClientProvider client={new QueryClient()}>
        <Composer
          snapshot={shot}
          chips={() => null}
          onSend={() => undefined}
          onStop={() => undefined}
          placeControl={
            <button
              type="button"
              data-test-place=""
              aria-label="where this chat runs"
            />
          }
        />
      </QueryClientProvider>,
    );
  });
}

const places = () => [...host.querySelectorAll("[data-test-place]")];

// Leo 2026-11-30: "remember we need to be able to toggle a chat on and off of autocloud". The chat's
// Local, Cloud, Auto control lived only in the location strip, which goes at the first send, so a
// started chat had no way to turn AutoCloud on or off from its composer (readback run 46503615544).
test("a started chat draws its place control in the composer's foot row", async () => {
  await render(snapshot(3));
  expect(places()).toHaveLength(1);
  expect(places()[0]!.closest(".acpmux-composer-foot")).not.toBeNull();
});

test("a new chat's place control stays out of the foot row (the strip owns it there)", async () => {
  await render(snapshot(0));
  expect(
    places().filter((each) => each.closest(".acpmux-composer-foot")),
  ).toHaveLength(0);
});
