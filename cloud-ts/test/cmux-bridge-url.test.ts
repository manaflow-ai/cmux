import { expect, test } from "bun:test";
import { CLOUD_MOUNT, cloudOf, controlPlaneUrl, LOCAL_URL, optionsFromEnv, terminalCommand } from "../apps/cmux-bridge/src/config.ts";

// Which control plane the bridge talks to (config.ts `controlPlaneUrl`): the one named for it (by the account's
// sign-in, `backendEnv`, or outright), else the one on this computer. No build carries a Cloud address of its own.

test("with nothing named, a build of any kind looks at this computer", () => {
  expect(controlPlaneUrl({})).toBe(LOCAL_URL);
  expect(optionsFromEnv({}).baseUrl).toBe(LOCAL_URL);
  for (const id of ["com.cmuxterm.app", "com.cmuxterm.app.nightly", "com.cmuxterm.app.debug.cloud.v2.v7"]) expect(controlPlaneUrl({ CMUX_BUNDLE_ID: id })).toBe(LOCAL_URL);
  expect(controlPlaneUrl({ CMUX_BUILD_SPACE: "dev:cloud-v2-v7" })).toBe(LOCAL_URL);
});

test("a URL named outright wins, with its trailing slashes dropped", () => {
  expect(controlPlaneUrl({ CMUX_CLOUD_V2_URL: "http://127.0.0.1:4791//" })).toBe("http://127.0.0.1:4791");
  expect(controlPlaneUrl({ CMUX_CLOUD_V2_URL: "https://plane.example", CMUX_BUILD_SPACE: "dev:x" })).toBe("https://plane.example");
  expect(controlPlaneUrl({ CMUX_CLOUD_V2_URL: `https://api.example${CLOUD_MOUNT}/` })).toBe(`https://api.example${CLOUD_MOUNT}`);
});

test("Cloud is mounted on the API an account signs in to, whatever the environment", () => {
  expect(CLOUD_MOUNT).toBe("/v1/cloud/v2");
  expect(cloudOf("https://cloud-api.cmux.dev")).toBe("https://cloud-api.cmux.dev/v1/cloud/v2");
  expect(cloudOf("https://cmux-api-development.debussy.workers.dev/")).toBe("https://cmux-api-development.debussy.workers.dev/v1/cloud/v2");
  expect(cloudOf("https://cmux-api-staging.debussy.workers.dev")).toBe("https://cmux-api-staging.debussy.workers.dev/v1/cloud/v2");
  // A backend on this computer.
  expect(cloudOf("http://127.0.0.1:8787")).toBe("http://127.0.0.1:8787/v1/cloud/v2");
  // Never plain http elsewhere, a login in the URL, or anything that is not an origin.
  for (const bad of ["http://api.example", "https://u:p@api.example", "https://api.example/x", "https://api.example/?q=1", "not a url", "", undefined]) expect(cloudOf(bad)).toBeUndefined();
});

test("the terminal command names the control plane the bridge resolved", () => {
  const local = terminalCommand({ CMUX_BUILD_SPACE: "dev:x", CMUX_CLOUD_V2_TOKEN_COMMAND: `["x"]` }, "/bridge", true);
  expect(local).toContain(`CMUX_CLOUD_V2_URL='${LOCAL_URL}'`);
  const hosted = terminalCommand({ CMUX_CLOUD_V2_URL: `https://api.example${CLOUD_MOUNT}`, CMUX_CLOUD_V2_TOKEN_COMMAND: `["x"]` }, "/bridge", true);
  expect(hosted).toContain(`CMUX_CLOUD_V2_URL='https://api.example${CLOUD_MOUNT}'`);
});
