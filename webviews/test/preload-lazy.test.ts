import { expect, test } from "bun:test";
import { isGithubRefsWasmCurrent } from "../scripts/gen-github-refs-wasm.mjs";
import { isPerfBudgetGateAttached } from "./support/perfBudgetGate";

test("isGithubRefsWasmCurrent verifies the generated wasm in-process without spawning bun", () => {
  expect(isGithubRefsWasmCurrent()).toBe(true);
});

test("lazy __cmuxPaneStrings proxy serves the English table and preserves delete/restore descriptor", () => {
  const scope = globalThis as Record<string, unknown>;
  const beforeDesc = Object.getOwnPropertyDescriptor(scope, "__cmuxPaneStrings");
  const table = scope.__cmuxPaneStrings as Record<string, Record<string, string>>;
  expect(table).toBeDefined();
  expect(typeof table.en).toBe("object");
  expect(Object.keys(table.en).length).toBeGreaterThan(50);
  expect("en" in table).toBe(true);
  expect(Object.keys({ ...table })).toContain("en");

  delete scope.__cmuxPaneStrings;
  expect(scope.__cmuxPaneStrings).toBeUndefined();
  scope.__cmuxPaneStrings = table;
  const afterDesc = Object.getOwnPropertyDescriptor(scope, "__cmuxPaneStrings");
  expect(Object.is(beforeDesc?.value, afterDesc?.value)).toBe(true);
  expect(afterDesc?.get).toBe(beforeDesc?.get);
  expect(afterDesc?.set).toBe(beforeDesc?.set);
});

test("lazy jsdom plugin patches requestAnimationFrame clock and Element.getAnimations on demand", async () => {
  const { JSDOM } = await import("jsdom");
  const dom = new JSDOM("<!doctype html><div id=x></div>", { pretendToBeVisual: true });
  try {
    const div = dom.window.document.getElementById("x")!;
    expect(typeof div.getAnimations).toBe("function");
    expect(div.getAnimations()).toEqual([]);

    const before = performance.now();
    const frameTime = await new Promise<number>((resolve) => {
      dom.window.requestAnimationFrame((ts) => resolve(ts));
    });
    expect(frameTime).toBeGreaterThanOrEqual(before - 1);
  } finally {
    dom.window.close();
  }
});

test("lazy playwright plugin wraps chromium.launch with system Chrome and perf budget instrumentation", async () => {
  const pw = await import("playwright");
  expect(typeof pw.chromium.launch).toBe("function");
  // Proves useSystemChrome(chromium) ran on demand when playwright was first imported.
  expect((pw.chromium as unknown as Record<symbol, unknown>)[Symbol.for("cmux.systemChrome")]).toBe(true);
  // Proves attachPerfBudgetGate attached its listener to Playwright's client instrumentation.
  if (process.env.CMUX_PERF_BUDGET_GATE !== "off") {
    expect(isPerfBudgetGateAttached([pw.chromium, pw.webkit, pw.firefox])).toBe(true);
  }
});
