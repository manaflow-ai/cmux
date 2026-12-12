import { expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import type { CloudClient } from "@cloud-ts/client";
import { catalogAsk, parseEnvFile, readCatalog, references, resolveRefs } from "../apps/cmux-bridge/src/catalog.ts";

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

test("the snapshots are answered in the shape cmux's menu reads; a list that fails is empty and says why", async () => {
  const p = plane({
    "GET /v1/snapshots": () => ({ snapshots: [{ id: "snap_1", machineId: "m", name: "warm", size: "sm", teamId: null, createdAt: 1_700_000_000_000, createdBy: null }] }),
  });
  expect(await catalogAsk(p.client, "list")).toEqual({ snapshots: [{ id: "snap_1", name: "warm", created_at: new Date(1_700_000_000_000).toISOString(), size: "sm" }] });
  // Environments are cmux's own store: this bridge never reads or writes them.
  expect(p.calls.map(([method, path]) => `${method} ${path}`)).toEqual(["GET /v1/snapshots"]);
  const down = await readCatalog(plane({}).client);
  expect(down.snapshots).toEqual([]);
  expect(down.error).toContain("/v1/snapshots");
  await expect(catalogAsk(p.client, "update:{}")).rejects.toThrow(/cloud_catalog takes list/);
});

test("an env file's lines: export, quotes and comments", () => {
  const read = parseEnvFile(["# note", "export A=1", 'B="two words" ', "C='x#y'", "D=plain # trailing", "bad line", 'E="a\\nb"'].join("\n"));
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
  expect(() => references("[]")).toThrow(/cloud_env_refs/);
});
