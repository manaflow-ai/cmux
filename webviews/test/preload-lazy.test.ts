import { expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { mkdtempSync, mkdirSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { isGithubRefsWasmCurrent } from "../scripts/gen-github-refs-wasm.mjs";
import { isPerfBudgetGateAttached } from "./support/perfBudgetGate";
import { perRunSentinelConfig, sentinelIsCurrent, writePerRunSentinel } from "./support/preloadSentinel";

test("isGithubRefsWasmCurrent verifies the generated wasm in-process without spawning bun", () => {
  expect(isGithubRefsWasmCurrent()).toBe(true);
});

test("gen-github-refs-wasm.mjs CLI entrypoint still runs when invoked through a symlinked path", () => {
  const dir = mkdtempSync(path.join(os.tmpdir(), "cmux-wasm-symlink-"));
  try {
    const target = fileURLToPath(new URL("../scripts/gen-github-refs-wasm.mjs", import.meta.url));
    const link = path.join(dir, "gen-github-refs-wasm.mjs");
    symlinkSync(target, link);
    const res = spawnSync(process.execPath, [link, "--print-key"], { encoding: "utf8" });
    expect(res.status).toBe(0);
    expect(res.stdout.trim()).toMatch(/^[0-9a-f]{16}$/);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("perRunSentinelConfig requires a per-run identity, avoids .json suffix, and invalidates on runKey or output drift", () => {
  const tmpBase = mkdtempSync(path.join(os.tmpdir(), "cmux-sentinel-test-"));
  try {
    const persistentCache = path.join(tmpBase, "nested", "persistent", "vite-transforms");
    mkdirSync(persistentCache, { recursive: true });
    // Persistent directory outside a direct tmpdir child and without CI/shared-servers env is rejected.
    expect(
      perRunSentinelConfig({ CMUX_WEB_TEST_TIMEOUT_MS: "30000", CMUX_VITE_TRANSFORM_CACHE: persistentCache }, tmpBase),
    ).toBeNull();
    // Direct `<tmpdir>/vite-transforms` without a per-run marker is also rejected.
    const directCache = path.join(tmpBase, "vite-transforms");
    mkdirSync(directCache, { recursive: true });
    expect(
      perRunSentinelConfig({ CMUX_WEB_TEST_TIMEOUT_MS: "30000", CMUX_VITE_TRANSFORM_CACHE: directCache }, tmpBase),
    ).toBeNull();

    // Under GitHub Actions, the stamp is non-.json and bound to GITHUB_RUN_ID / attempt / sha / shard.
    const fakeRoot = path.join(tmpBase, "fake-webviews");
    mkdirSync(fakeRoot, { recursive: true });
    writeFileSync(path.join(fakeRoot, "a.json"), '{"v":1}');
    const tracked = ["a.json"] as const;

    const run1 = perRunSentinelConfig(
      {
        CMUX_WEB_TEST_TIMEOUT_MS: "30000",
        CMUX_VITE_TRANSFORM_CACHE: directCache,
        GITHUB_RUN_ID: "1001",
        GITHUB_RUN_ATTEMPT: "1",
        GITHUB_SHA: "aaaa",
        CMUX_WEB_TEST_SHARD: "1",
      },
      tmpBase,
    );
    expect(run1).not.toBeNull();
    expect(run1!.sentinelFile.endsWith(".json")).toBe(false);
    expect(run1!.sentinelFile.endsWith(".stamp")).toBe(true);
    expect(sentinelIsCurrent(run1!, fakeRoot, tracked)).toBe(false);

    writePerRunSentinel(run1!, fakeRoot, tracked);
    expect(sentinelIsCurrent(run1!, fakeRoot, tracked)).toBe(true);

    // Changing runKey (next CI run / attempt / SHA / shard) invalidates even if the stamp file exists.
    const run2 = perRunSentinelConfig(
      {
        CMUX_WEB_TEST_TIMEOUT_MS: "30000",
        CMUX_VITE_TRANSFORM_CACHE: directCache,
        GITHUB_RUN_ID: "1002",
        GITHUB_RUN_ATTEMPT: "1",
        GITHUB_SHA: "bbbb",
        CMUX_WEB_TEST_SHARD: "1",
      },
      tmpBase,
    );
    expect(run2).not.toBeNull();
    expect(sentinelIsCurrent(run2!, fakeRoot, tracked)).toBe(false);

    // Modifying a tracked output invalidates even within the same runKey.
    writeFileSync(path.join(fakeRoot, "a.json"), '{"v":2,"extra":true}');
    expect(sentinelIsCurrent(run1!, fakeRoot, tracked)).toBe(false);

    // Local `mktemp -d` child `<tmpBase>/run-xyz/vite-transforms` is accepted with unique parent identity.
    const localRunParent = path.join(tmpBase, "run-xyz");
    const localRunCache = path.join(localRunParent, "vite-transforms");
    mkdirSync(localRunCache, { recursive: true });
    const localCfg = perRunSentinelConfig(
      { CMUX_WEB_TEST_TIMEOUT_MS: "30000", CMUX_VITE_TRANSFORM_CACHE: localRunCache },
      tmpBase,
    );
    expect(localCfg).not.toBeNull();
    writePerRunSentinel(localCfg!, fakeRoot, tracked);
    expect(sentinelIsCurrent(localCfg!, fakeRoot, tracked)).toBe(true);
  } finally {
    rmSync(tmpBase, { recursive: true, force: true });
  }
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
  // This test never launches a browser; dynamic specifier keeps it outside the browser lane while
  // verifying that preload's lazy Bun.plugin onLoad hook patches the module on first import.
  const moduleName = ["play", "wright"].join("");
  const pw = (await import(moduleName)) as {
    chromium: { launch: unknown } & Record<symbol, unknown>;
    webkit: unknown;
    firefox: unknown;
  };
  expect(typeof pw.chromium.launch).toBe("function");
  // Proves useSystemChrome(chromium) ran on demand when playwright was first imported.
  expect((pw.chromium as unknown as Record<symbol, unknown>)[Symbol.for("cmux.systemChrome")]).toBe(true);
  // Proves attachPerfBudgetGate attached its listener to Playwright's client instrumentation.
  if (process.env.CMUX_PERF_BUDGET_GATE !== "off") {
    expect(isPerfBudgetGateAttached([pw.chromium, pw.webkit, pw.firefox])).toBe(true);
  }
});
