import { describe, expect, it } from "vitest";
import { NODE_COMPATIBLE_WORKER_TESTS } from "../support/node-compatible-worker-tests.ts";

const vitestConfigRaw = import.meta.glob("../../vitest.config.ts", {
  query: "?raw",
  import: "default",
  eager: true,
})["../../vitest.config.ts"];

const rawSources: Record<string, unknown> = {
  ...import.meta.glob("../workers/**/*.ts", { query: "?raw", import: "default", eager: true }),
  ...import.meta.glob("../support/**/*.ts", { query: "?raw", import: "default", eager: true }),
  ...import.meta.glob("../../src/**/*.ts", { query: "?raw", import: "default", eager: true }),
};

const STATIC_IMPORT_RE = /(?:^|[\n;])\s*(?:import|export)\s+(?!type\b)(?:[^;'"`]*?\s+from\s+)?["']([^"']+)["']/g;
const DYNAMIC_IMPORT_RE = /\bimport\(\s*["']([^"']+)["']\s*\)/g;
const MULTILINE_TYPE_IMPORT_RE =
  /(?:^|[\n;])\s*(?:import|export)\s+type\s+(?:\{[^}]*\}|[\w$*,\s]+?)\s+from\s+["'][^"']+["']/g;
const SINGLELINE_TYPE_IMPORT_RE = /(?:^|[\n;])\s*(?:import|export)\s+type\b[^\n]*/g;

function extractRuntimeImportSpecifiers(source: string): Array<string> {
  const runtimeSource = source
    .replace(MULTILINE_TYPE_IMPORT_RE, "")
    .replace(SINGLELINE_TYPE_IMPORT_RE, "");
  const out: Array<string> = [];
  for (const regex of [STATIC_IMPORT_RE, DYNAMIC_IMPORT_RE]) {
    regex.lastIndex = 0;
    for (const match of runtimeSource.matchAll(regex)) {
      if (match[1]) out.push(match[1]);
    }
  }
  return out;
}

function normalizePosix(parts: ReadonlyArray<string>): string {
  const stack: Array<string> = [];
  for (const part of parts) {
    if (part === "" || part === ".") continue;
    if (part === "..") {
      if (stack.length > 0 && stack[stack.length - 1] !== "..") stack.pop();
      else stack.push("..");
    } else {
      stack.push(part);
    }
  }
  return stack.join("/");
}

function resolveGlobKey(fromKey: string, specifier: string): string | null {
  const baseDir = fromKey.slice(0, fromKey.lastIndexOf("/"));
  const resolved = normalizePosix([...baseDir.split("/"), ...specifier.split("/")]);
  const candidates = [
    ...(specifier.endsWith(".js") ? [resolved.replace(/\.js$/, ".ts")] : []),
    resolved,
    `${resolved}.ts`,
    `${resolved}/index.ts`,
  ];
  for (const candidate of candidates) {
    if (typeof rawSources[candidate] === "string") return candidate;
  }
  return null;
}

function findRuntimeCloudflareImport(entryKey: string, seen = new Set<string>()): string | null {
  if (seen.has(entryKey)) return null;
  seen.add(entryKey);
  const source = rawSources[entryKey];
  if (typeof source !== "string") return null;
  for (const specifier of extractRuntimeImportSpecifiers(source)) {
    if (specifier.startsWith("cloudflare:") || specifier.startsWith("@cloudflare/") || specifier.endsWith(".wasm")) {
      return `${entryKey} -> ${specifier}`;
    }
    if (specifier.startsWith(".")) {
      const next = resolveGlobKey(entryKey, specifier);
      if (next) {
        const hit = findRuntimeCloudflareImport(next, seen);
        if (hit) return hit;
      }
    }
  }
  return null;
}

describe("NODE_COMPATIBLE_WORKER_TESTS manifest", () => {
  it("lists unique, sorted, existing test/workers/*.test.ts files with no runtime cloudflare or wasm imports", () => {
    const sorted = [...NODE_COMPATIBLE_WORKER_TESTS].sort();
    expect([...NODE_COMPATIBLE_WORKER_TESTS]).toEqual(sorted);
    expect(new Set(NODE_COMPATIBLE_WORKER_TESTS).size).toBe(NODE_COMPATIBLE_WORKER_TESTS.length);

    for (const rel of NODE_COMPATIBLE_WORKER_TESTS) {
      expect(rel).toMatch(/^test\/workers\/.*\.test\.ts$/);
      const globKey = `../workers/${rel.slice("test/workers/".length)}`;
      expect(typeof rawSources[globKey], `${rel} must exist under test/workers/`).toBe("string");
      expect(findRuntimeCloudflareImport(globKey), `${rel} must not import cloudflare or wasm at runtime`).toBeNull();
    }
  });

  it("detects multi-line and dynamic runtime imports while ignoring type-only imports", () => {
    const multiLine = 'import {\n  env,\n} from "cloudflare:workers"\n';
    expect(extractRuntimeImportSpecifiers(multiLine)).toContain("cloudflare:workers");

    const dynamicImport = 'const mod = await import("cloudflare:test")';
    expect(extractRuntimeImportSpecifiers(dynamicImport)).toContain("cloudflare:test");

    const typeOnly = 'import type {\n  Fetcher,\n} from "@cloudflare/workers-types"\n';
    expect(extractRuntimeImportSpecifiers(typeOnly)).toEqual([]);

    const aliasBeforeRuntime = 'export type Foo = string\nimport { env } from "cloudflare:workers"\n';
    expect(extractRuntimeImportSpecifiers(aliasBeforeRuntime)).toContain("cloudflare:workers");
  });

  it("partitions test/workers/**/*.test.ts disjointly between the node and workerd projects in vitest.config.ts", () => {
    expect(typeof vitestConfigRaw).toBe("string");
    if (typeof vitestConfigRaw !== "string") return;
    expect(vitestConfigRaw).toContain('name: "node"');
    expect(vitestConfigRaw).toContain("include: nodeCompatibleWorkerTests");
    expect(vitestConfigRaw).toContain('name: "workerd"');
    expect(vitestConfigRaw).toContain('include: ["test/workers/**/*.test.ts"]');
    expect(vitestConfigRaw).toContain("exclude: nodeCompatibleWorkerTests");
  });
});
