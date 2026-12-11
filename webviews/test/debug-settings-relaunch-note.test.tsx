// Debug Settings page: a key the app reads only at launch says "Needs a relaunch" (the app's
// `relaunch_text` row field, DebugSettingsModel.pageRow), as the Swift window's row does; a live key
// says nothing. A variant switch with `readCadence: .launch` (plans/cmux-next/debug-settings.md,
// "Variants") showed no note on the page before, so a person switching it saw nothing change.
import { afterAll, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import { settleReact } from "./support/domTeardown";
import { until } from "./support/until";
import type { TunableControl } from "../src/pages/debug-settings/types";

const scope = globalThis as Record<string, unknown>;
const names = [
  "window",
  "document",
  "navigator",
  "HTMLElement",
  "HTMLInputElement",
  "Element",
  "Node",
  "MouseEvent",
  "KeyboardEvent",
  "FocusEvent",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "IS_REACT_ACT_ENVIRONMENT",
] as const;
const saved = names.map((name) => [name, scope[name]] as const);
let dom: JSDOM;

beforeAll(() => {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", {
    url: "http://localhost/debug-settings/",
    pretendToBeVisual: true,
  });
  const win = dom.window as unknown as Record<string, unknown>;
  for (const name of names) scope[name] = name === "window" ? dom.window : win[name];
  scope.IS_REACT_ACT_ENVIRONMENT = true;
  scope.getComputedStyle = dom.window.getComputedStyle.bind(dom.window);
  scope.requestAnimationFrame = (callback: FrameRequestCallback) =>
    setTimeout(() => callback(Date.now()), 0) as unknown as number;
  scope.cancelAnimationFrame = (handle: number) => clearTimeout(handle);
});

afterAll(async () => {
  await settleReact();
  dom.window.close();
  for (const [name, value] of saved) {
    if (value === undefined) delete scope[name];
    else scope[name] = value;
  }
});

test("a launch-time row says it needs a relaunch, a live row does not", async () => {
  const { createRoot } = await import("react-dom/client");
  const { DebugSettingsPage } = await import("../src/pages/debug-settings/DebugSettingsPage");
  const { DebugSettingsStore } = await import("../src/pages/debug-settings/store");
  const { MockDebugTunablesProvider } = await import("../src/pages/debug-settings/mockProvider");
  const { UiProvider } = await import("../src/ui/UiProvider");
  const { createStrings } = await import("../src/pages/shared/i18n");
  const choice: TunableControl = {
    type: "choice",
    options: [
      { value: "a", title: "A" },
      { value: "b", title: "B" },
    ],
  };
  const provider = new MockDebugTunablesProvider(
    [
      { key: "variants.demo.live", section: "variants", label: "demo.live", help: "", control: choice, default: "a" },
      {
        key: "variants.demo.launch",
        section: "variants",
        label: "demo.launch",
        help: "",
        control: choice,
        default: "a",
        launch: true,
      },
    ],
    [{ id: "variants", title: "Variants", symbol: "arrow.triangle.branch" }],
  );
  const store = new DebugSettingsStore(provider);
  const host = document.getElementById("root")!;
  let root: Root | undefined;
  await act(async () => {
    root = createRoot(host);
    root.render(
      <UiProvider container={host}>
        <DebugSettingsPage store={store} strings={createStrings({}, ["en"])} />
      </UiProvider>,
    );
  });
  await until(
    () => host.querySelector('[data-testid="ds.row.variants.demo.launch"]') !== null,
    () => act(async () => {}),
  );
  const launchRow = host.querySelector('[data-testid="ds.row.variants.demo.launch"]')!;
  const liveRow = host.querySelector('[data-testid="ds.row.variants.demo.live"]')!;
  expect(launchRow.querySelector('[data-testid="ds.relaunch.variants.demo.launch"]')?.textContent).toBe(
    "Needs a relaunch",
  );
  expect(liveRow.querySelector('[data-testid^="ds.relaunch."]')).toBeNull();
  act(() => root?.unmount());
});
