import { afterAll, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { parseMinted } from "../apps/cmux-bridge/src/auth.ts";
import { LOCAL_URL, PRODUCTION_URL, backendEnv, controlPlaneUrl, hostedSibling } from "../apps/cmux-bridge/src/config.ts";
import { removeDir, tempDir } from "./tmp.ts";

// Which control plane a build talks to when its environment names none. A tagged dev build's launch environment
// does not reach the bridge, so the bridge reads the API its account is on from the app's own token command and
// takes that deployment's Cloud v2. Production is never reached this way.

const dir = tempDir("bridge-backend-test");
afterAll(() => removeDir(dir));

const DEV_API = "https://cmux-api-development.debussy.workers.dev";
const DEV_V2 = "https://cmux-cloud-v2-development.debussy.workers.dev";
const printed = (apiOrigin: string) => JSON.stringify({ access_token: "acct.jwt.one", expires_in: 600, api_origin: apiOrigin, team: "team_0123456789abcdef0123" });
const COMMAND = JSON.stringify(["/App/bin/cmux", "--json", "auth", "token"]);
let n = 0;
const state = () => `${dir}/state-${n++}`;

test("a development or staging API's Cloud v2 is its sibling; production and anything else has none", () => {
  expect(hostedSibling(DEV_API)).toBe(DEV_V2);
  expect(hostedSibling("https://cmux-api-staging.debussy.workers.dev/")).toBe("https://cmux-cloud-v2-staging.debussy.workers.dev");
  expect(hostedSibling("https://cmux-api.debussy.workers.dev")).toBeUndefined();
  expect(hostedSibling("https://cmux-api-production.debussy.workers.dev")).toBeUndefined();
  expect(hostedSibling("https://api.cmux.com")).toBeUndefined();
  expect(hostedSibling("http://cmux-api-development.debussy.workers.dev")).toBeUndefined();
  expect(hostedSibling("https://cmux-api-development.debussy.workers.dev.evil.test")).toBeUndefined();
  expect(hostedSibling(undefined)).toBeUndefined();
});

test("the token command's api_origin is read with the token", () => {
  expect(parseMinted(printed(DEV_API))?.apiOrigin).toBe(DEV_API);
  expect(parseMinted("bare-token")?.apiOrigin).toBeUndefined();
});

test("a tagged dev build with nothing named takes the backend its account is on", async () => {
  const env = { CMUX_BUILD_SPACE: "dev:cloud-v2-v10", CMUX_CLOUD_V2_TOKEN_COMMAND: COMMAND, CMUX_CLOUD_V2_STATE: state() };
  // Without it, a dev build looks at this computer.
  expect(controlPlaneUrl(env)).toBe(LOCAL_URL);
  const ran: string[][] = [];
  const run = async (argv: string[]) => {
    ran.push(argv);
    return printed(DEV_API);
  };
  const named = await backendEnv(env, { run, now: () => 1_000 });
  expect(controlPlaneUrl(named)).toBe(DEV_V2);
  expect(ran).toEqual([["/App/bin/cmux", "--json", "auth", "token"]]);
  // The next bridge (one starts with every chat) does not ask again within ten minutes, and no token is kept.
  expect(controlPlaneUrl(await backendEnv(env, { run, now: () => 500_000 }))).toBe(DEV_V2);
  expect(ran.length).toBe(1);
  const kept = readFileSync(`${env.CMUX_CLOUD_V2_STATE}/backend.json`, "utf8");
  expect(kept).toContain(DEV_API);
  expect(kept).not.toContain("acct.jwt.one");
  await backendEnv(env, { run, now: () => 700_000 });
  expect(ran.length).toBe(2);
});

test("a named backend, a fixed token, a signed-out cmux and a production account change nothing", async () => {
  const never = async () => {
    throw new Error("the token command must not run");
  };
  const dev = { CMUX_BUILD_SPACE: "dev:cloud-v2-v10", CMUX_CLOUD_V2_TOKEN_COMMAND: COMMAND };
  for (const env of [
    { ...dev, CMUX_CLOUD_V2_URL: "http://127.0.0.1:4791", CMUX_CLOUD_V2_STATE: state() },
    { ...dev, CMUX_CLOUD_V2_DEV_URL: "http://127.0.0.1:4791", CMUX_CLOUD_V2_STATE: state() },
    { ...dev, CMUX_CLOUD_V2_TOKEN: "tok", CMUX_CLOUD_V2_STATE: state() },
    // No way to sign in: nothing to ask.
    { CMUX_BUILD_SPACE: "dev:cloud-v2-v10", CMUX_CLOUD_V2_STATE: state() },
  ])
    expect(await backendEnv(env, { run: never })).toBe(env);
  // Signed out: the command prints no token.
  const out = { ...dev, CMUX_CLOUD_V2_STATE: state() };
  expect(await backendEnv(out, { run: async () => JSON.stringify({ code: "auth.signed_out" }) })).toBe(out);
  // A dev build signed in to production stays on this computer's control plane: never production's data.
  const prod = { ...dev, CMUX_CLOUD_V2_STATE: state() };
  const named = await backendEnv(prod, { run: async () => printed("https://cmux-api.debussy.workers.dev") });
  expect(controlPlaneUrl(named)).toBe(LOCAL_URL);
});

test("a program started by hand in a development build's bundle finds its backend by the cmux beside it", async () => {
  // No build space, no token command: a shipped build's environment, which names the placeholder.
  const env = { CMUX_CLOUD_V2_STATE: state() };
  expect(controlPlaneUrl(env)).toBe(PRODUCTION_URL);
  const named = await backendEnv(env, { command: ["/App/bin/cmux", "--json", "auth", "token"], run: async () => printed(DEV_API) });
  expect(controlPlaneUrl(named)).toBe(DEV_V2);
  // A production account's build keeps production's.
  const prod = { CMUX_CLOUD_V2_STATE: state() };
  expect(controlPlaneUrl(await backendEnv(prod, { command: ["/App/bin/cmux"], run: async () => printed("https://api.cmux.com") }))).toBe(PRODUCTION_URL);
});
