import { readdirSync, readFileSync } from "node:fs"
import { dirname, join, resolve } from "node:path"
import { fileURLToPath } from "node:url"
import { describe, expect, it } from "vitest"
import { WORKERD_PREBUNDLED_DEPS } from "../test/setup/workerd-prebundled-deps.ts"

const apiRoot = resolve(dirname(fileURLToPath(import.meta.url)), "..")
const VI_MOCK_SPECIFIER_RE = /\bvi\.(?:mock|doMock)\(\s*["']([^"']+)["']/g

function packageRoot(specifier: string): string {
  if (specifier.startsWith("@")) {
    const [scope, name] = specifier.split("/")
    return `${scope}/${name}`
  }
  return specifier.split("/")[0] ?? specifier
}

function collectTestSourceFiles(dir: string): Array<string> {
  const out: Array<string> = []
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    const full = join(dir, entry.name)
    if (entry.isDirectory()) out.push(...collectTestSourceFiles(full))
    else if (entry.name.endsWith(".ts")) out.push(full)
  }
  return out
}

function extractMockedPackages(source: string): Array<string> {
  VI_MOCK_SPECIFIER_RE.lastIndex = 0
  const out: Array<string> = []
  for (const match of source.matchAll(VI_MOCK_SPECIFIER_RE)) {
    if (match[1]) out.push(match[1])
  }
  return out
}

describe("WORKERD_PREBUNDLED_DEPS", () => {
  it("lists unique, sorted direct non-workspace npm dependencies from package.json", () => {
    expect(WORKERD_PREBUNDLED_DEPS.length).toBeGreaterThan(0)
    const sorted = [...WORKERD_PREBUNDLED_DEPS].sort()
    expect([...WORKERD_PREBUNDLED_DEPS]).toEqual(sorted)
    expect(new Set(WORKERD_PREBUNDLED_DEPS).size).toBe(WORKERD_PREBUNDLED_DEPS.length)

    const pkg = JSON.parse(readFileSync(resolve(apiRoot, "package.json"), "utf8")) as {
      dependencies?: Record<string, string>
    }
    const deps = pkg.dependencies ?? {}
    for (const specifier of WORKERD_PREBUNDLED_DEPS) {
      const root = packageRoot(specifier)
      expect(deps[root], `${specifier} must be a direct dependency in backend/apps/api/package.json`).toBeDefined()
      expect(deps[root], `${specifier} must not be a workspace:* package`).not.toMatch(/^workspace:/)
    }
  })

  it("excludes any package targeted by vi.mock() or vi.doMock() in test/", () => {
    const prebundledRoots = new Set(WORKERD_PREBUNDLED_DEPS.map(packageRoot))
    const conflicts: Array<string> = []
    for (const file of collectTestSourceFiles(resolve(apiRoot, "test"))) {
      const source = readFileSync(file, "utf8")
      for (const mocked of extractMockedPackages(source)) {
        if (mocked.startsWith(".")) continue
        if (prebundledRoots.has(packageRoot(mocked))) {
          conflicts.push(`${file.slice(apiRoot.length + 1)} mocks ${mocked}`)
        }
      }
    }
    expect(conflicts).toEqual([])
  })

  it("detects both vi.mock and vi.doMock package targets", () => {
    expect(extractMockedPackages('vi.mock("jose", () => ({}))\nvi.doMock("effect/http", () => ({}))')).toEqual([
      "jose",
      "effect/http"
    ])
  })
})
