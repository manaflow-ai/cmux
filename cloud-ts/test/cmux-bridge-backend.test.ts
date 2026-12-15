import { afterAll, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { parseMinted } from "../apps/cmux-bridge/src/auth.ts";
import { LOCAL_URL, backendEnv, controlPlaneUrl } from "../apps/cmux-bridge/src/config.ts";
import { removeDir, tempDir } from "./tmp.ts";

// Which control plane a build talks to when its environment names none: the bridge reads the API its account is on
// from the app's own token command, and Cloud is mounted on that API. The same rule in every environment.

const dir = tempDir("bridge-backend-test");
afterAll(() => removeDir(dir));

const DEV_API = "https://cmux-api-development.debussy.workers.dev";
const DEV_V2 = `${DEV_API}/v1/cloud/v2`;
const PROD_API = "https://cloud-api.cmux.dev";
const printed = (apiOrigin: string) => JSON.stringify({ access_token: "acct.jwt.one", expires_in: 600, api_origin: apiOrigin, team: "team_0123456789abcdef0123" });
const COMMAND = JSON.stringify(["/App/bin/cmux", "--json", "auth", "token"]);
let n = 0;
const state = () => `${dir}/state-${n++}`;

test("the token command's api_origin is read with the token", () => {
  expect(parseMinted(printed(DEV_API))?.apiOrigin).toBe(DEV_API);
  expect(parseMinted("bare-token")?.apiOrigin).toBeUndefined();
});

test("a tagged dev build with nothing named takes the backend its account is on", async () => {
  const env = { CMUX_BUILD_SPACE: "dev:cloud-v2-v10", CMUX_CLOUD_V2_TOKEN_COMMAND: COMMAND, CMUX_CLOUD_V2_STATE: state() };
  // Without it, a build looks at this computer.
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

test("a named backend, a fixed token and a signed-out cmux change nothing", async () => {
  const never = async () => {
    throw new Error("the token command must not run");
  };
  const dev = { CMUX_BUILD_SPACE: "dev:cloud-v2-v10", CMUX_CLOUD_V2_TOKEN_COMMAND: COMMAND };
  for (const env of [
    { ...dev, CMUX_CLOUD_V2_URL: "http://127.0.0.1:4791", CMUX_CLOUD_V2_STATE: state() },
    { ...dev, CMUX_CLOUD_V2_TOKEN: "tok", CMUX_CLOUD_V2_STATE: state() },
    // No way to sign in: nothing to ask.
    { CMUX_BUILD_SPACE: "dev:cloud-v2-v10", CMUX_CLOUD_V2_STATE: state() },
  ])
    expect(await backendEnv(env, { run: never })).toBe(env);
  // Signed out: the command prints no token.
  const out = { ...dev, CMUX_CLOUD_V2_STATE: state() };
  expect(await backendEnv(out, { run: async () => JSON.stringify({ code: "auth.signed_out" }) })).toBe(out);
  // An API origin that is not one (plain http elsewhere) names nothing.
  const odd = { ...dev, CMUX_CLOUD_V2_STATE: state() };
  expect(controlPlaneUrl(await backendEnv(odd, { run: async () => printed("http://api.example") }))).toBe(LOCAL_URL);
});

test("a shipped build on a production account talks to production's API, and a dev build to the API it is signed in to", async () => {
  const shipped = { CMUX_BUNDLE_ID: "com.cmuxterm.app.nightly", CMUX_CLOUD_V2_TOKEN_COMMAND: COMMAND, CMUX_CLOUD_V2_STATE: state() };
  expect(controlPlaneUrl(await backendEnv(shipped, { run: async () => printed(PROD_API) }))).toBe(`${PROD_API}/v1/cloud/v2`);
  // A program started by hand finds its backend by the cmux beside it.
  const hand = { CMUX_CLOUD_V2_STATE: state() };
  expect(controlPlaneUrl(hand)).toBe(LOCAL_URL);
  expect(controlPlaneUrl(await backendEnv(hand, { command: ["/App/bin/cmux", "--json", "auth", "token"], run: async () => printed(DEV_API) }))).toBe(DEV_V2);
});
