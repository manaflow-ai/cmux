import { existsSync, readFileSync, statSync } from "node:fs"
import { dirname, resolve } from "node:path"
import { fileURLToPath } from "node:url"
import { describe, expect, it } from "vitest"
import { NODE_COMPATIBLE_API_TESTS } from "../test/setup/node-compatible-tests.ts"

const apiRoot = resolve(dirname(fileURLToPath(import.meta.url)), "..")
const STATIC_IMPORT_RE = /(?:^|[\n;])\s*(?:import|export)\s+(?!type\b)(?:[^;'"`]*?\s+from\s+)?["']([^"']+)["']/g
const DYNAMIC_IMPORT_RE = /\bimport\(\s*["']([^"']+)["']\s*\)/g
const MULTILINE_TYPE_IMPORT_RE = /(?:^|[\n;])\s*(?:import|export)\s+type\s+(?:\{[^}]*\}|[\w,\s]+?)\s+from\s+["'][^"']+["']/g
const SINGLELINE_TYPE_IMPORT_RE = /(?:^|[\n;])\s*(?:import|export)\s+type\b[^\n]*/g

function extractRuntimeImportSpecifiers(source: string): Array<string> {
  const runtimeSource = source
    .replace(MULTILINE_TYPE_IMPORT_RE, "")
    .replace(SINGLELINE_TYPE_IMPORT_RE, "")
  const out: Array<string> = []
  for (const regex of [STATIC_IMPORT_RE, DYNAMIC_IMPORT_RE]) {
    regex.lastIndex = 0
    for (const match of runtimeSource.matchAll(regex)) {
      if (match[1]) out.push(match[1])
    }
  }
  return out
}

function resolveLocalModule(fromFile: string, specifier: string): string | null {
  const base = resolve(dirname(fromFile), specifier)
  const candidates = [
    ...(specifier.endsWith(".js") ? [base.replace(/\.js$/, ".ts")] : []),
    base,
    `${base}.ts`,
    resolve(base, "index.ts"),
  ]
  for (const candidate of candidates) {
    if (existsSync(candidate) && statSync(candidate).isFile()) return candidate
  }
  return null
}

function findRuntimeCloudflareImport(entryFile: string, seen = new Set<string>()): string | null {
  const full = resolve(entryFile)
  if (seen.has(full)) return null
  seen.add(full)
  for (const specifier of extractRuntimeImportSpecifiers(readFileSync(full, "utf8"))) {
    if (specifier.startsWith("cloudflare:") || specifier.startsWith("@cloudflare/") || specifier.endsWith(".wasm")) {
      return `${full} -> ${specifier}`
    }
    if (specifier.startsWith(".")) {
      const next = resolveLocalModule(full, specifier)
      if (next) {
        const hit = findRuntimeCloudflareImport(next, seen)
        if (hit) return hit
      }
    }
  }
  return null
}

describe("NODE_COMPATIBLE_API_TESTS manifest", () => {
  it("lists unique, sorted, existing test/*.test.ts files with no runtime cloudflare or wasm imports", () => {
    const sorted = [...NODE_COMPATIBLE_API_TESTS].sort()
    expect([...NODE_COMPATIBLE_API_TESTS]).toEqual(sorted)
    expect(new Set(NODE_COMPATIBLE_API_TESTS).size).toBe(NODE_COMPATIBLE_API_TESTS.length)

    for (const rel of NODE_COMPATIBLE_API_TESTS) {
      expect(rel).toMatch(/^test\/.*\.test\.ts$/)
      const full = resolve(apiRoot, rel)
      expect(existsSync(full), `${rel} must exist`).toBe(true)
      expect(findRuntimeCloudflareImport(full), `${rel} must not import cloudflare or wasm at runtime`).toBeNull()
    }
  })

  it("detects multi-line and dynamic runtime cloudflare imports while ignoring multi-line type-only imports", () => {
    const multiLineRuntime = `import {\n  env,\n  exports,\n} from "cloudflare:test"\n`
    expect(extractRuntimeImportSpecifiers(multiLineRuntime)).toContain("cloudflare:test")

    const dynamicRuntime = `const mod = await import("cloudflare:workers")`
    expect(extractRuntimeImportSpecifiers(dynamicRuntime)).toContain("cloudflare:workers")

    const multiLineTypeOnly = `import type {\n  DurableObject,\n} from "cloudflare:workers"\n`
    expect(extractRuntimeImportSpecifiers(multiLineTypeOnly)).toEqual([])

    const semicolonFreeAliasBeforeRuntime = `export type Foo = string\nimport { env } from "cloudflare:test"\n`
    expect(extractRuntimeImportSpecifiers(semicolonFreeAliasBeforeRuntime)).toContain("cloudflare:test")
  })

  it("partitions test/**/*.test.ts disjointly between the node and workerd projects in vitest.config.ts", () => {
    const configText = readFileSync(resolve(apiRoot, "vitest.config.ts"), "utf8")
    expect(configText).toContain('name: "node"')
    expect(configText).toContain("include: nodeCompatibleTests")
    expect(configText).toContain('name: "workerd"')
    expect(configText).toContain('include: ["test/**/*.test.ts"]')
    expect(configText).toContain("exclude: nodeCompatibleTests")
  })
})
