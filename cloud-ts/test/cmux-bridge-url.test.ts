import { expect, test } from "bun:test";
import { backendMissing, controlPlaneUrl, LOCAL_URL, optionsFromEnv, PRODUCTION_URL, terminalCommand } from "../apps/cmux-bridge/src/config.ts";

// Which control plane the bridge talks to (config.ts `controlPlaneUrl`): a shipped build's is
// production, a tagged dev build's is its own, and a URL named outright wins.

test("a shipped build talks to production, which is a placeholder that reaches nothing yet", () => {
  expect(controlPlaneUrl({})).toBe(PRODUCTION_URL);
  expect(optionsFromEnv({}).baseUrl).toBe(PRODUCTION_URL);
  expect(new URL(PRODUCTION_URL).hostname.endsWith(".invalid")).toBe(true);
  expect(backendMissing(controlPlaneUrl({}))).toBe(true);
});

test("a tagged dev build never falls through to production", () => {
  const dev = { CMUX_BUILD_SPACE: "dev:cloud-v2-v7" };
  expect(controlPlaneUrl(dev)).toBe(LOCAL_URL);
  expect(controlPlaneUrl({ ...dev, CMUX_CLOUD_V2_DEV_URL: "https://dev.example/" })).toBe("https://dev.example");
  expect(backendMissing(controlPlaneUrl(dev))).toBe(false);
  // A debug bundle id is a dev build even when its launcher passed no space.
  expect(controlPlaneUrl({ CMUX_BUNDLE_ID: "com.cmuxterm.app.debug.cloud.v2.v7" })).toBe(LOCAL_URL);
  expect(controlPlaneUrl({ CMUX_BUNDLE_ID: "com.cmuxterm.app.debug" })).toBe(LOCAL_URL);
  expect(controlPlaneUrl({ CMUX_BUNDLE_ID: "com.cmuxterm.app.nightly" })).toBe(PRODUCTION_URL);
  expect(controlPlaneUrl({ CMUX_BUNDLE_ID: "com.cmuxterm.app" })).toBe(PRODUCTION_URL);
  // An empty space is no dev build.
  expect(controlPlaneUrl({ CMUX_BUILD_SPACE: " " })).toBe(PRODUCTION_URL);
  // The dev URL alone does not make a shipped build a dev build.
  expect(controlPlaneUrl({ CMUX_CLOUD_V2_DEV_URL: "https://dev.example" })).toBe(PRODUCTION_URL);
});

test("a URL named outright wins, with its trailing slashes dropped", () => {
  expect(controlPlaneUrl({ CMUX_CLOUD_V2_URL: "http://127.0.0.1:4791//" })).toBe("http://127.0.0.1:4791");
  expect(controlPlaneUrl({ CMUX_CLOUD_V2_URL: "https://plane.example", CMUX_BUILD_SPACE: "dev:x" })).toBe("https://plane.example");
  expect(backendMissing("https://plane.example")).toBe(false);
});

test("the terminal command names the control plane the bridge resolved", () => {
  const dev = terminalCommand({ CMUX_BUILD_SPACE: "dev:x", CMUX_CLOUD_V2_TOKEN_COMMAND: `["x"]` }, "/bridge", true);
  expect(dev).toContain(`CMUX_CLOUD_V2_URL='${LOCAL_URL}'`);
  const shipped = terminalCommand({ CMUX_CLOUD_V2_TOKEN_COMMAND: `["x"]` }, "/bridge", true);
  expect(shipped).toContain(`CMUX_CLOUD_V2_URL='${PRODUCTION_URL}'`);
});
