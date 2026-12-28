import { describe, expect, test } from "bun:test"
import { mkdtempSync, readdirSync, readFileSync, writeFileSync, mkdirSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { SchemaValidator } from "../../tools/json-schema.ts"
import { checkPalette, validatePackage } from "../../tools/validate-manifest.ts"
import { generate, scopeFor } from "../../tools/gen-cmux-global.ts"
import { loadAppCatalogs, schemaType } from "../../tools/app-catalogs.ts"
import { pack } from "../../tools/pack.ts"

const root = join(import.meta.dir, "../..")
const schema = new SchemaValidator(JSON.parse(readFileSync(join(root, "schema/cmux-app.schema.json"), "utf8")))
const fixtures = join(root, "schema/fixtures")

describe("manifest schema", () => {
  for (const f of readdirSync(join(fixtures, "valid"))) {
    test(`valid/${f}`, () => expect(schema.validate(JSON.parse(readFileSync(join(fixtures, "valid", f), "utf8")))).toEqual([]))
  }
  for (const f of readdirSync(join(fixtures, "invalid")).filter((f) => !f.endsWith(".expect.json"))) {
    test(`invalid/${f}`, () => {
      const expected = JSON.parse(readFileSync(join(fixtures, "invalid", f.replace(".json", ".expect.json")), "utf8"))
      const errors = schema.validate(JSON.parse(readFileSync(join(fixtures, "invalid", f), "utf8")))
      expect(errors.some((e) => e.path === expected.path && e.code === expected.code)).toBe(true)
    })
  }
})

// Palette fixtures live in fixtures/palette/ until the Swift manifest validator
// (CmuxNextApps) knows contributes.paletteScopes; sync-app-runtime.sh copies only
// fixtures/{valid,invalid}. They run the schema plus the manifest-level palette rules.
describe("palette manifest fixtures", () => {
  const dir = join(fixtures, "palette")
  const check = (manifest: Record<string, unknown>) => {
    const errors = schema.validate(manifest)
    return errors.length ? errors : checkPalette(manifest).errors
  }
  for (const f of readdirSync(join(dir, "valid"))) {
    test(`palette/valid/${f}`, () => expect(check(JSON.parse(readFileSync(join(dir, "valid", f), "utf8")))).toEqual([]))
  }
  for (const f of readdirSync(join(dir, "invalid")).filter((f) => !f.endsWith(".expect.json"))) {
    test(`palette/invalid/${f}`, () => {
      const expected = JSON.parse(readFileSync(join(dir, "invalid", f.replace(".json", ".expect.json")), "utf8"))
      const errors = check(JSON.parse(readFileSync(join(dir, "invalid", f), "utf8")))
      expect(errors.map((e) => `${e.path} ${e.code}`)).toContain(`${expected.path} ${expected.code}`)
    })
  }
})

describe("package validation", () => {
  const pkg = (manifest: object, files: Record<string, string> = {}) => {
    const dir = mkdtempSync(join(tmpdir(), "cmux-app-"))
    writeFileSync(join(dir, "cmux-app.json"), JSON.stringify(manifest))
    for (const [p, c] of Object.entries(files)) {
      mkdirSync(join(dir, p, ".."), { recursive: true })
      writeFileSync(join(dir, p), c)
    }
    return dir
  }
  const base = { manifestVersion: 1, id: "local/x", name: "X", version: "1.0.0", description: "d", engines: { cmux: "^1.0" } }
  test("missing render export is reported", () => {
    const r = validatePackage(pkg({ ...base, main: "dist/main.js", contributes: { sidebarSections: [{ id: "s", title: "S", render: "renderS" }] } }, { "dist/main.js": "globalThis.__cmuxAppExports = { other() {} }" }))
    expect(r.errors.map((e) => e.code)).toContain("export.missing")
  })
  test("duplicate contribution ids are reported", () => {
    const r = validatePackage(pkg({ ...base, main: "m.js", contributes: { sidebarSections: [{ id: "a", title: "A", render: "r" }], commands: [{ id: "a", title: "A", run: "r" }] } }, { "m.js": "var __cmuxAppExports = { r() {} }" }))
    expect(r.errors.map((e) => e.code)).toContain("contribution.duplicate")
  })
  test("publisher must equal the repository owner", () => {
    const r = validatePackage(pkg({ ...base, id: "alice/x", repository: "https://github.com/bob/x" }))
    expect(r.errors.map((e) => e.code)).toContain("publisher.mismatch")
  })
  test("reserved publishers need a manaflow-ai repository", () => {
    const r = validatePackage(pkg({ ...base, id: "cmux/x", repository: "https://github.com/mallory/x" }))
    expect(r.errors.map((e) => e.code)).toContain("publisher.reserved")
  })
  // The daemon refuses a whole package whose v2 manifest has a text field past the schema's cap, so the
  // store never lists it; `build.ts --check` must fail on it and name the field and its length.
  test("a v2 manifest field over its length cap is reported with the field and its length", () => {
    const v2 = { manifestVersion: 2, id: "local/x", name: "X", version: "1.0.0", description: "x".repeat(412) }
    const r = validatePackage(pkg(base, { "cmux-app.v2.json": JSON.stringify(v2) }))
    const long = r.errors.find((e) => e.path === "cmux-app.v2.json/description")
    expect(long?.code).toBe("maxLength")
    expect(long?.message).toBe("must have at most 300 characters (has 412)")
    expect(validatePackage(pkg(base, { "cmux-app.v2.json": JSON.stringify({ ...v2, description: "d" }) })).errors).toEqual([])
  })
  test("files outside `files` are reported", () => {
    const r = validatePackage(pkg({ ...base, main: "src/m.js", files: ["dist/"] }, { "src/m.js": "var __cmuxAppExports = { a() {} }" }))
    expect(r.errors.map((e) => e.code)).toContain("path.notInFiles")
  })
  const paletteManifest = (source: Record<string, unknown>, detail?: Record<string, unknown>) => ({
    ...base,
    main: "m.js",
    contributes: { paletteScopes: [{ id: "notes", title: "Notes", source, ...(detail ? { detail } : {}) }] }
  })
  test("palette source and detail exports must exist in main", () => {
    const r = validatePackage(pkg(paletteManifest({ kind: "snapshot", export: "corpus" }, { export: "noteDetail" }), { "m.js": "var __cmuxAppExports = { other: palette.snapshot(() => []) }" }))
    expect(r.errors.map((e) => `${e.path} ${e.code}`)).toEqual(["/contributes/paletteScopes/0/source/export export.missing", "/contributes/paletteScopes/0/detail/export export.missing"])
  })
  test("a palette export of the wrong kind is reported", () => {
    const r = validatePackage(pkg(paletteManifest({ kind: "query", export: "corpus" }), { "m.js": "var __cmuxAppExports = { corpus: palette.snapshot(() => [act('a.b', {})]) }" }))
    expect(r.errors.map((e) => e.code)).toEqual(["export.kind"])
  })
  test("an op source outside the catalog is a warning", () => {
    const r = validatePackage(pkg({ ...base, contributes: { paletteScopes: [{ id: "notes", title: "Notes", source: { kind: "op", op: "note.search", item: { id: "$.id", title: "$.t" } } }] } }))
    expect(r.ok).toBe(true)
    expect(r.warnings.map((e) => e.code)).toContain("op.unknown")
  })
  test("sample apps are valid", () => {
    const samples = join(root, "../../../samples/apps")
    for (const name of ["github-prs", "running-agents", "agent-status", "palette-notes"]) {
      const r = validatePackage(join(samples, name))
      expect({ name, errors: r.errors }).toEqual({ name, errors: [] })
    }
  })
})

describe("generator", () => {
  test("deterministic and matches the checked-in files", () => {
    const a = generate()
    expect(generate()).toEqual(a)
    for (const [name, content] of Object.entries(a)) expect(readFileSync(join(root, "generated", name), "utf8")).toBe(content)
  })
  test("scope derivation", () => {
    expect(scopeFor("workspace.list", { class: "read" })).toBe("workspace:read")
    expect(scopeFor("tab.focus", { class: "mutation" })).toBe("workspace:write")
    expect(scopeFor("terminal.input.write", { class: "mutation" })).toBe("terminal:execute")
    expect(scopeFor("terminal.close", { class: "mutation" })).toBeNull()
    expect(scopeFor("install.revoke", { class: "mutation", risk: "destructive" })).toBeNull()
    expect(scopeFor("team.directory", { class: "read", risk: "read" })).toBe("team:read")
    // A read of the whole team's files from a retired team VM: a person's session only (cx-lyvg).
    expect(scopeFor("team_vm.retired.export", { class: "mutation", risk: "mutate-shared" })).toBeNull()
    expect(scopeFor("team.audit.list", { class: "read", risk: "read" })).toBeNull()
    expect(scopeFor("team.members.remove", { class: "mutation", risk: "destructive" })).toBeNull()
  })
  test("first-party app catalog ops get scopes and typed clients", () => {
    const files = generate()
    const scopes = JSON.parse(files["scopes.json"]!).ops
    expect(scopes["rd.session.start"]).toEqual({ scope: "rd:execute", class: "mutation" })
    expect(scopes["rd.session.list"]).toEqual({ scope: "rd:read", class: "read" })
    expect(JSON.parse(files["ops.json"]!).ops).toContain("rd.session.start")
    expect(files["cmux-app.d.ts"]).toContain("owner `app:cmux/remote-desktop`")
    expect(files["cmux-app.d.ts"]).toContain('start: CmuxOp<{ host: string; target?: string; mode?: "view" | "control" }, { session: string; tab: string }>')
  })
  test("app catalog fragments are validated", () => {
    const dir = mkdtempSync(join(tmpdir(), "cmux-app-catalogs-"))
    mkdirSync(join(dir, "bad/catalog"), { recursive: true })
    writeFileSync(join(dir, "bad/cmux-app.v2.json"), JSON.stringify({ catalog: "catalog/c.json" }))
    writeFileSync(join(dir, "bad/catalog/c.json"), JSON.stringify({ family: "bad", operations: [{ name: "bad.x" }] }))
    expect(() => loadAppCatalogs(dir)).toThrow(/bad\/catalog\/c.json/)
  })
  // The runtime answers `cmux.<name>` from its own members first (cmux.ts createCmux), so a catalog
  // family with a member's name (the `theme.scheme.*` ops, `integrations.*`) is unreachable as
  // `cmux.theme.scheme`. The d.ts once declared both, and TypeScript took the family: an extension
  // could not write `cmux.theme.success` (the SDK's own example did not type-check).
  test("CmuxGlobal declares each member once, as the runtime answers it", async () => {
    const dts = generate()["cmux-app.d.ts"]!
    const body = dts.slice(dts.indexOf("interface CmuxGlobal {"), dts.indexOf("\n}\ndeclare const cmux"))
    const members = [...body.matchAll(/^  (?:readonly )?([A-Za-z_$][\w$]*)[:(<]/gm)].map((m) => m[1]!)
    expect(members.filter((m, i) => members.indexOf(m) !== i)).toEqual([])
    expect(body).toContain("readonly theme: CmuxTheme")
    const { createCmux } = await import("../src/cmux.ts")
    const runtime = Reflect.ownKeys(createCmux(() => undefined)).filter((k): k is string => typeof k === "string")
    for (const name of runtime) if (name !== "callRaw" && name !== "CmuxError") expect({ name, declared: members.includes(name) }).toEqual({ name, declared: true })
  })
  test("JSON Schema to TypeScript", () => {
    expect(schemaType({ type: "object", properties: { a: { type: "integer" }, b: { type: "array", items: { enum: ["x", "y"] } } }, required: ["a"] }))
      .toBe('{ a: number; b?: Array<"x" | "y"> }')
    expect(schemaType({ type: "object", additionalProperties: false })).toBe("Record<string, never>")
    expect(schemaType({ oneOf: [{ type: "string" }, { type: "null" }] })).toBe("string | null")
  })
})

describe("native code tiers", () => {
  const dir = (manifest: object) => {
    const d = mkdtempSync(join(tmpdir(), "cmux-app-native-"))
    writeFileSync(join(d, "cmux-app.json"), JSON.stringify(manifest))
    return d
  }
  const base = { manifestVersion: 1, version: "1.0.0", name: "N", description: "d", engines: { cmux: "^1.0" } }
  test("third-party native server and native pane are refused", () => {
    const r = validatePackage(dir({ ...base, id: "octo/n", repository: "https://github.com/octo/n", server: { kind: "native", binary: "x", hosts: ["local"] }, contributes: { paneKinds: [{ id: "p", title: "P", renderer: "native", nativeView: "x.view" }] } }))
    expect(r.errors.filter((e) => e.code === "tier.native").map((e) => e.path)).toEqual(["/server/kind", "/contributes/paneKinds/0/renderer"])
  })
  test("first-party native server is accepted", () => {
    const d = dir({ ...base, id: "cmux/tasks", repository: "https://github.com/manaflow-ai/cmux", server: { kind: "native", binary: "cmux-tasks", args: ["serve"], hosts: ["team-vm", "local"], data: "durable" }, contributes: { paneKinds: [{ id: "board", title: "Tasks", renderer: "native", nativeView: "tasks.board" }] } })
    expect(validatePackage(d).errors).toEqual([])
  })
})

describe("pack", () => {
  // An extension copied out of a cmux checkout (a sample a person installs) has no
  // node_modules and no tsconfig `paths`: `cmux-extension-sdk` resolves to the SDK
  // `cmux ext dev` hands over, and the folder's own copy still wins when it has one.
  const sdk = join(root, "../cmux-extension-sdk/typescript/src/index.ts")
  const outside = () => {
    const d = mkdtempSync(join(tmpdir(), "cmux-pack-"))
    mkdirSync(join(d, "src"))
    writeFileSync(join(d, "src/main.ts"), `import { section, Text } from "cmux-extension-sdk"\nexport const renderHello = section(() => Text("hi"))\n`)
    return d
  }

  test("an extension outside a checkout builds on the SDK it is handed", async () => {
    const d = outside()
    await expect(pack(d)).rejects.toThrow()
    const built = await pack(d, { sdk })
    expect(built).toMatch(/\bvar renderHello\s*=\s*section\(/)
    expect(built).toContain("globalThis.__cmuxAppExports")
  })

  test("the folder's own copy of the SDK comes first", async () => {
    const d = outside()
    mkdirSync(join(d, "node_modules/cmux-extension-sdk"), { recursive: true })
    writeFileSync(join(d, "node_modules/cmux-extension-sdk/package.json"), JSON.stringify({ name: "cmux-extension-sdk", main: "index.js" }))
    writeFileSync(join(d, "node_modules/cmux-extension-sdk/index.js"), `export const section = (r) => r; export const Text = (t) => "own copy " + t\n`)
    const built = await pack(d, { sdk })
    expect(built).toContain("own copy ")
  })

  test("unused SDK scope and event tables are tree-shaken out of packed bundles", async () => {
    const built = await pack(outside(), { sdk })
    expect(built).not.toContain("scopes_default")
    expect(built).not.toContain("events_default")
    expect(built.length).toBeLessThan(4096)

    const d = mkdtempSync(join(tmpdir(), "cmux-pack-meta-"))
    mkdirSync(join(d, "src"))
    writeFileSync(join(d, "src/main.ts"), `import { API_VERSION, EVENT_STREAMS, scopeFor } from "cmux-extension-sdk"\nexport const info = () => ({ api: API_VERSION, count: EVENT_STREAMS.length, scope: scopeFor("workspace.changed") })\n`)
    const withMeta = await pack(d, { sdk })
    const box: Record<string, unknown> = {}
    new Function("globalThis", withMeta)(box)
    const info = (box.__cmuxAppExports as { info(): { api: string; count: number; scope: string } }).info()
    expect(info.api).toBe(JSON.parse(readFileSync(join(root, "generated/scopes.json"), "utf8")).apiVersion)
    expect(info.count).toBe(Object.keys(JSON.parse(readFileSync(join(root, "schema/v2/events.json"), "utf8")).events).length)
    expect(info.scope).toBe("workspace:read")
  })
})
