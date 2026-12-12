// Debug Settings > Dev Knobs (DEV builds): the page draws the Rust catalog the Swift provider passes
// as `state.devKnobs`, a preset bar above every selection, and the floating HUD (`view: "hud"`).
// Leo, 2026-12-10: "i want to also have it be really easy to run through some debug/dev build
// specific settings that would be useful, e.g. at high load or whatever as options".
// A NIGHTLY state (no devKnobs) shows none of it.
import { afterAll, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import { settleReact } from "./support/domTeardown";
import { until } from "./support/until";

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

async function mount(
  setup: (provider: import("../src/pages/debug-settings/mockProvider").MockDebugTunablesProvider) => void,
) {
  const { createRoot } = await import("react-dom/client");
  const { DebugSettingsPage } = await import("../src/pages/debug-settings/DebugSettingsPage");
  const { DebugSettingsStore } = await import("../src/pages/debug-settings/store");
  const { MockDebugTunablesProvider } = await import("../src/pages/debug-settings/mockProvider");
  const { UiProvider } = await import("../src/ui/UiProvider");
  const { createStrings } = await import("../src/pages/shared/i18n");
  const provider = new MockDebugTunablesProvider();
  setup(provider);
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
    () => host.querySelector(".ds-page, .ds-hud") !== null && !host.querySelector(".ds-empty"),
    () => act(async () => {}),
  );
  const q = (testId: string) => host.querySelector<HTMLElement>(`[data-testid="${testId}"]`);
  const click = async (testId: string) => {
    await act(async () => {
      q(testId)!.click();
    });
    await act(async () => {});
  };
  return { provider, host, q, click, unmount: () => act(() => root?.unmount()) };
}

test("a NIGHTLY page (no devKnobs) shows no dev knobs entry and no preset bar", async () => {
  const page = await mount(() => {});
  expect(page.q("ds.section.all")).not.toBeNull();
  expect(page.q("ds.section.dev-knobs")).toBeNull();
  expect(page.q("ds.knobs.presets")).toBeNull();
  expect(page.q("ds.knobs")).toBeNull();
  expect(page.q("ds.copyJSON")).not.toBeNull();
  page.unmount();
});

test("dev knobs: sidebar entry first, preset bar, rows by section, presets and resets send intents", async () => {
  const { MockDevKnobs } = await import("../src/pages/debug-settings/mockDevKnobs");
  const page = await mount((provider) => {
    provider.devKnobs = new MockDevKnobs();
    provider.selection = "dev-knobs";
  });
  const sidebar = page.host.querySelectorAll(".ds-sidebar-row");
  expect(sidebar[0]?.getAttribute("data-testid")).toBe("ds.section.dev-knobs");
  expect(sidebar[0]?.getAttribute("aria-current")).toBe("true");
  expect(page.q("ds.knobs.preset.off")?.getAttribute("aria-pressed")).toBe("true");
  expect(page.q("ds.knobs.preset.custom")).toBeNull();
  // Every catalog section and the wired badge.
  for (const id of ["load", "network", "daemon", "render", "logging", "flags", "time", "data"])
    expect(page.q(`ds.knobs.section.${id}`)).not.toBeNull();
  expect(page.q("ds.knob.wired.log.agents")?.textContent).toBe("stub");
  expect(page.q("ds.knob.wired.daemon.stall")?.textContent).toBe("live");
  expect(page.q("ds.knobs.profile.default")).toBeNull();

  await page.click("ds.knobs.preset.high-load");
  expect(page.provider.calls.at(-1)).toEqual({ op: "cmux.debug.knobs.preset", params: { preset: "high-load" } });
  expect(page.q("ds.knobs.preset.high-load")?.getAttribute("aria-pressed")).toBe("true");
  expect(page.q("ds.knobs.preset.off")?.getAttribute("aria-pressed")).toBe("false");
  expect(page.q("ds.knob.load.cpuThreads")?.getAttribute("data-changed")).toBe("true");
  expect(page.q("ds.knobs.process.load")?.textContent).toContain("pid 48213");

  // A hand edit over the preset is Custom; its reset sends value null.
  await page.click("ds.knob.control.net.offline");
  expect(page.provider.calls.at(-1)).toEqual({
    op: "cmux.debug.knobs.set",
    params: { key: "net.offline", value: true },
  });
  expect(page.q("ds.knobs.preset.custom")).not.toBeNull();
  await page.click("ds.knob.reset.net.offline");
  expect(page.provider.calls.at(-1)).toEqual({
    op: "cmux.debug.knobs.set",
    params: { key: "net.offline", value: null },
  });
  expect(page.q("ds.knobs.preset.custom")).toBeNull();
  expect(page.q("ds.knobs.preset.high-load")?.getAttribute("aria-pressed")).toBe("true");

  await page.click("ds.knobs.profile.fresh");
  expect(page.provider.calls.at(-1)).toEqual({ op: "cmux.debug.knobs.profile", params: { action: "fresh" } });
  expect(page.q("ds.knobs.profile.default")).not.toBeNull();

  // The preset bar stays on every selection.
  await page.click("ds.section.all");
  expect(page.q("ds.knobs")).toBeNull();
  expect(page.q("ds.knobs.presets")).not.toBeNull();
  expect(page.q("ds.copyJSON")).not.toBeNull();
  page.unmount();
});

test("dev knobs: problems show inline and at the top, failed processes name their error", async () => {
  const { MockDevKnobs } = await import("../src/pages/debug-settings/mockDevKnobs");
  const page = await mount((provider) => {
    const knobs = new MockDevKnobs();
    knobs.problems = [
      { key: "daemon.delayMs", message: "daemon.delayMs takes 0 to 10000, not 99999" },
      { key: null, message: "dev-knobs.json is version 2; this build reads 1" },
    ];
    knobs.processErrors = { load: "exited with status 1" };
    provider.devKnobs = knobs;
    provider.selection = "dev-knobs";
  });
  expect(page.q("ds.knob.problem.daemon.delayMs")?.textContent).toContain("not 99999");
  expect(page.q("ds.knobs.problem")?.textContent).toContain("version 2");
  expect(page.q("ds.knobs.process.load")?.getAttribute("data-status")).toBe("error");
  expect(page.q("ds.knobs.process.load")?.textContent).toContain("exited with status 1");
  page.unmount();
});

test("the HUD view: presets in a column, the live switches, no sidebar", async () => {
  const { MockDevKnobs } = await import("../src/pages/debug-settings/mockDevKnobs");
  const page = await mount((provider) => {
    provider.devKnobs = new MockDevKnobs(undefined, "offline");
    provider.view = "hud";
  });
  expect(page.q("ds.hud")).not.toBeNull();
  expect(page.host.querySelector(".ds-sidebar")).toBeNull();
  expect(page.q("ds.knobs.presets")?.getAttribute("data-vertical")).toBe("true");
  expect(page.q("ds.knobs.preset.offline")?.getAttribute("aria-pressed")).toBe("true");
  for (const key of ["render.fpsOverlay", "net.offline", "daemon.stall"])
    expect(page.q(`ds.hud.toggle.${key}`)).not.toBeNull();
  expect(page.q("ds.knob.control.net.offline")?.getAttribute("aria-checked")).toBe("true");
  await page.click("ds.knob.control.daemon.stall");
  expect(page.provider.calls.at(-1)).toEqual({
    op: "cmux.debug.knobs.set",
    params: { key: "daemon.stall", value: true },
  });
  await page.click("ds.hud.close");
  expect(page.provider.calls.at(-1)).toEqual({ op: "cmux.debug.knobs.hud", params: { open: false } });
  page.unmount();
});
