import { expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import type { CloudClient } from "@cloud-ts/client";
import type { EnvironmentInfo } from "@cloud-ts/protocol/ext/env";
import { catalogAsk, catalogEnvironment, parseEnvFile, readCatalog, references, resolveRefs, updateRequest } from "../apps/cmux-bridge/src/catalog.ts";

const info = (over: Partial<EnvironmentInfo> = {}): EnvironmentInfo => ({
  id: "env_1",
  name: "paint",
  teamId: null,
  createdBy: "u_1",
  repo: { owner: "acme", name: "paint", url: "https://github.com/acme/paint" },
  setup: "bun install",
  envKeys: ["API_URL"],
  hasGitToken: false,
  size: "sm" as EnvironmentInfo["size"],
  spares: 0,
  maxAgeMs: null,
  fetchOnStart: false,
  status: "ready",
  staleReason: null,
  snapshot: null,
  build: null,
  createdAt: 1_700_000_000_000,
  updatedAt: 1_700_000_100_000,
  ...over,
});

/** A control plane that answers from `routes` and records each call. */
function plane(routes: Record<string, (body: unknown) => unknown>) {
  const calls: [string, string, unknown][] = [];
  const client = {
    call: async (method: string, path: string, body?: unknown) => {
      calls.push([method, path, body]);
      const route = routes[`${method} ${path}`];
      if (!route) throw new Error(`no route ${method} ${path}`);
      return route(body);
    },
  } as unknown as CloudClient;
  return { client, calls };
}

test("an environment is answered in the shape cmux's editor reads, with names and never values", () => {
  const e = catalogEnvironment(info());
  expect(e).toMatchObject({ id: "env_1", scope: "personal", name: "paint", setup_script: "bun install", repo: "acme/paint", status: "ready" });
  expect(e.env_vars).toEqual([{ name: "API_URL", value: "" }]);
  expect(e.secrets).toEqual([]);
  expect(e.created_at).toBe(new Date(1_700_000_000_000).toISOString());
  expect(catalogEnvironment(info({ teamId: "t_1", setup: "" }))).toMatchObject({ scope: "team", setup_script: null });
});

test("the lists are read together, and one that fails leaves the other", async () => {
  const p = plane({
    "GET /v1/environments": () => ({ environments: [info()] }),
    "GET /v1/snapshots": () => ({ snapshots: [{ id: "snap_1", machineId: "m", name: "warm", size: "sm", teamId: null, createdAt: 1_700_000_000_000, createdBy: null }] }),
  });
  const c = await readCatalog(p.client);
  expect(c.environments.map((e) => e.id)).toEqual(["env_1"]);
  expect(c.snapshots).toEqual([{ id: "snap_1", name: "warm", created_at: new Date(1_700_000_000_000).toISOString(), size: "sm" }]);
  expect(c.error).toBeUndefined();
  const half = await readCatalog(plane({ "GET /v1/environments": () => ({ environments: [] }) }).client);
  expect(half.snapshots).toEqual([]);
  expect(half.error).toContain("/v1/snapshots");
});

test("Save sends the name, the script and whole sets of variables; it never writes a set it cannot complete", () => {
  expect(updateRequest({ name: " paint 2 ", setup_script: null }, info())).toEqual({ name: "paint 2", setup: "" });
  // Every stored name given a value again: the set is replaced.
  expect(updateRequest({ env_vars: [{ name: "API_URL", value: "https://a.test" }, { name: "MODE", value: "dev" }] }, info())).toEqual({
    env: { API_URL: "https://a.test", MODE: "dev" },
  });
  // Nothing changed (the stored name with its empty value): no variables are written.
  expect(updateRequest({ env_vars: [{ name: "API_URL", value: "" }] }, info())).toEqual({});
  // A new variable beside a stored one whose value is not given would drop the stored one.
  expect(() => updateRequest({ env_vars: [{ name: "API_URL", value: "" }, { name: "MODE", value: "dev" }] }, info())).toThrow(/API_URL/);
  expect(() => updateRequest({ env_vars: [] }, info())).toThrow(/API_URL/);
  expect(() => updateRequest({ set_secrets: [{ name: "TOKEN", value: "x" }] }, info())).toThrow(/no secrets/);
});

test("asks: get, update, create from a repository, derive finds before it makes, delete", async () => {
  const p = plane({
    "GET /v1/environments/env_1": () => ({ environment: info() }),
    "PATCH /v1/environments/env_1": (body) => ({ environment: info({ name: (body as { name: string }).name }) }),
    "GET /v1/environments": () => ({ environments: [info()] }),
    "POST /v1/environments": (body) => ({ environment: info({ id: "env_2", name: (body as { name: string }).name, repo: { owner: "acme", name: "site", url: "" } }) }),
    "DELETE /v1/environments/env_1": () => ({ ok: true }),
  });
  expect((await catalogAsk(p.client, "get:env_1")).environment?.id).toBe("env_1");
  expect((await catalogAsk(p.client, `update:${JSON.stringify({ id: "env_1", patch: { name: "blue" } })}`)).environment?.name).toBe("blue");
  expect(p.calls.at(-1)).toEqual(["PATCH", "/v1/environments/env_1", { name: "blue" }]);
  // The repository's environment exists: nothing is made.
  const found = await catalogAsk(p.client, `derive:${JSON.stringify({ repo: "Acme/Paint" })}`);
  expect(found.environment?.id).toBe("env_1");
  expect(p.calls.some(([method]) => method === "POST")).toBe(false);
  const made = await catalogAsk(p.client, `derive:${JSON.stringify({ repo: "github:acme/site", ref: "main" })}`);
  expect(made.environment?.id).toBe("env_2");
  expect(p.calls.at(-1)).toEqual(["POST", "/v1/environments", { name: "acme/site", repo: { owner: "acme", name: "site", ref: "main" } }]);
  await expect(catalogAsk(p.client, `create:${JSON.stringify({ name: "bare" })}`)).rejects.toThrow(/repository/);
  expect(await catalogAsk(p.client, "delete:env_1")).toEqual({ deleted: "env_1" });
  await expect(catalogAsk(p.client, "explode")).rejects.toThrow(/cloud_catalog takes/);
});

test("an env file's lines: export, quotes and comments", () => {
  const read = parseEnvFile(['# note', 'export A=1', 'B="two words" ', "C='x#y'", "D=plain # trailing", "bad line", 'E="a\\nb"'].join("\n"));
  expect(Object.fromEntries(read)).toEqual({ A: "1", B: "two words", C: "x#y", D: "plain", E: "a\nb" });
});

test("variables by reference are read from the chat's folder only, and a secret-shaped name is withheld", () => {
  const dir = mkdtempSync(join(tmpdir(), "cv2-refs-"));
  const outside = mkdtempSync(join(tmpdir(), "cv2-out-"));
  writeFileSync(join(dir, ".env"), "API_URL=https://a.test\nOPENAI_API_KEY=sk-not-sent\n");
  mkdirSync(join(dir, "app"));
  writeFileSync(join(dir, "app", ".env.local"), "MODE=dev\n");
  writeFileSync(join(outside, ".env"), "STOLEN=yes\n");
  symlinkSync(join(outside, ".env"), join(dir, "link.env"));
  const refs = references(
    JSON.stringify({
      API_URL: "folder:.env#API_URL",
      MODE: "folder:app/.env.local#MODE",
      OPENAI_API_KEY: "folder:.env#OPENAI_API_KEY",
      GONE: "folder:.env#GONE",
      UP: "folder:../.env#UP",
      LINK: "folder:link.env#STOLEN",
      DEP: "env:env_1",
      "bad name": "folder:.env#API_URL",
    }),
  );
  expect(Object.keys(refs)).not.toContain("bad name");
  const read = resolveRefs(dir, refs);
  expect(read.values).toEqual({ API_URL: "https://a.test", MODE: "dev" });
  expect(read.skipped.map((s) => s.name).sort()).toEqual(["DEP", "GONE", "LINK", "OPENAI_API_KEY", "UP"]);
  // What is said of a skipped variable never holds a value.
  expect(JSON.stringify(read.skipped)).not.toContain("sk-not-sent");
  expect(resolveRefs(undefined, { API_URL: "folder:.env#API_URL" }).values).toEqual({});
});
