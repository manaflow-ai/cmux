import { afterAll, beforeAll, expect, test } from "bun:test";
import { rmSync } from "node:fs";
import type { Capabilities } from "@cloud-ts/protocol/ext/capabilities";
import { capabilitiesFeature } from "../server/control/src/features/capabilities.ts";
import { repoDir } from "../server/control/src/features/repos.ts";
import { start } from "../server/control/src/main.ts";

// One answer with what a client would otherwise keep a table of, and the host's own view on top of it.

const TOKEN = "caps-token";
const dir = `/tmp/cloud-ts-capabilities-test-${process.pid}`;
const opts = { port: 0, pool: {}, warmAgents: "", idlePauseMs: 0, development: false, apiToken: TOKEN, env: {} };
let app: Awaited<ReturnType<typeof start>>;
let extended: Awaited<ReturnType<typeof start>>;
const get = async (a: typeof app) =>
  (await (await fetch(`${a.url}/v1/capabilities`, { headers: { authorization: `Bearer ${TOKEN}` } })).json()) as Capabilities;

beforeAll(async () => {
  app = await start({ ...opts, dataDir: `${dir}/a` });
  extended = await start({
    ...opts,
    dataDir: `${dir}/b`,
    features: [
      capabilitiesFeature({
        extend: (base) => ({
          ...base,
          surface: "host",
          plan: { cloud: true, enforced: true, upgrade: "pro" },
          sizes: base.sizes.map((s) => ({ ...s, allowed: s.vcpu <= 4 })),
          largestSize: "md",
          features: { ...base.features, github: "host" },
          refusalCodes: [...base.refusalCodes, "cloud_setup_required"],
          runtimes: {
            default: "machine",
            machine: { enabled: true },
            workspace: { enabled: true, forkModes: ["isolated"] },
          },
        }),
      }),
    ],
  });
});
afterAll(async () => {
  app.stop();
  extended.stop();
  rmSync(dir, { recursive: true, force: true });
});

test("the answer lists sizes, the default, agents, limits, features and refusal codes", async () => {
  const c = await get(app);
  expect(c.sizes.map((s) => s.id)).toEqual(["sm", "md", "lg", "xl", "2xl"]);
  expect(c.sizes.every((s) => s.allowed)).toBe(true); // nothing is gated by plan here
  expect(c.plan.enforced).toBe(false);
  expect(c.defaultSize).toBe("sm");
  expect(c.largestSize).toBe("2xl");
  expect(Array.isArray(c.harnesses)).toBe(true); // filled by the machines that report their agents
  expect(c.caps.folderBytes).toBeGreaterThan(0);
  expect(c.features.capabilities).toBe(true);
  expect(c.features.folderLink).toBe(false); // this computer's machines cannot mount a linked folder
  expect(c.refusalCodes).toContain("cloud_size_locked");
  expect(c.runtimes).toEqual({
    default: "machine",
    machine: { enabled: true },
    workspace: { enabled: false, forkModes: [] },
  });
});

test("a host changes the answer before it is sent", async () => {
  const c = await get(extended);
  expect(c.surface).toBe("host");
  expect(c.sizes.filter((s) => s.allowed).map((s) => s.id)).toEqual(["sm", "md"]);
  expect(c.largestSize).toBe("md");
  expect(c.features.github).toBe("host");
  expect(c.refusalCodes).toContain("cloud_setup_required");
  expect(c.runtimes).toEqual({
    default: "machine",
    machine: { enabled: true },
    workspace: { enabled: true, forkModes: ["isolated"] },
  });
});

test("no sign-in: refused like any route", async () => {
  expect((await fetch(`${app.url}/v1/capabilities`)).status).toBe(401);
});

test("a deployment names the folder a repository is checked out in", () => {
  const repo = { url: "https://github.com/acme/app.git", owner: "acme", name: "app" };
  expect(repoDir(repo, {})).toBeUndefined();
  expect(repoDir(repo, { CLOUD_TS_REPO_DIR: "work/{name}" })).toBe("work/app");
  expect(repoDir(repo, { CLOUD_TS_REPO_DIR: "src/{owner}/{name}" })).toBe("src/acme/app");
  expect(repoDir(repo, { CLOUD_TS_REPO_DIR: "../{name}" })).toBeUndefined();
  expect(repoDir({ ...repo, owner: "" }, { CLOUD_TS_REPO_DIR: "src/{owner}/{name}" })).toBeUndefined();
});

test("a start sent twice under one clientRef is one thread", async () => {
  const post = async (clientRef: string) =>
    (
      (await (
        await fetch(`${app.url}/v1/threads`, {
          method: "POST",
          headers: { authorization: `Bearer ${TOKEN}`, "content-type": "application/json" },
          body: JSON.stringify({ agent: "echo", prompt: "hi", clientRef }),
        })
      ).json()) as { thread: { id: string } }
    ).thread.id;
  const first = await post("chat-1");
  expect(await post("chat-1")).toBe(first);
  expect(await post("chat-2")).not.toBe(first);
  // Reusing the same clientRef with different inputs is rejected with 409.
  const mismatch = await fetch(`${app.url}/v1/threads`, {
    method: "POST",
    headers: { authorization: `Bearer ${TOKEN}`, "content-type": "application/json" },
    body: JSON.stringify({ agent: "echo", prompt: "different prompt", clientRef: "chat-1" }),
  });
  expect(mismatch.status).toBe(409);
  expect(((await mismatch.json()) as { code?: string }).code).toBe("idempotency_key_mismatch");
});
