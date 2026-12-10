import { readFileSync } from "node:fs"
import { join } from "node:path"
import { describe, expect, it } from "vitest"
import { FRONT_ROUTES, frontConfig, stripComments } from "../scripts/front-config.ts"

const dir = join(__dirname, "..")
const api = JSON.parse(stripComments(readFileSync(join(dir, "wrangler.jsonc"), "utf8"))) as { routes?: unknown; env: Record<string, { name: string; routes?: unknown; durable_objects: { bindings: Array<{ name: string; script_name?: string }> } }> }
const front = JSON.parse(stripComments(readFileSync(join(dir, "wrangler.front.jsonc"), "utf8"))) as {
  main: string
  env: Record<string, { name: string; routes?: unknown; observability?: unknown; services: Array<{ binding: string; service: string }>; durable_objects: { bindings: Array<{ name: string; class_name: string; script_name: string }> }; migrations?: unknown }>
}

describe("wrangler.front.jsonc", () => {
  it("is what scripts/front-config.ts writes from wrangler.jsonc", () => {
    expect(readFileSync(join(dir, "wrangler.front.jsonc"), "utf8")).toBe(frontConfig(readFileSync(join(dir, "wrangler.jsonc"), "utf8")))
  })

  it("binds every namespace of each environment where its API Worker binds it, and owns no class", () => {
    for (const [env, block] of Object.entries(api.env)) {
      const f = front.env[env]!
      expect(f.name).toBe(`${block.name}-front`)
      expect(f.migrations).toBeUndefined()
      expect(f.services).toContainEqual({ binding: "API", service: block.name })
      expect(f.durable_objects.bindings.map((b) => [b.name, b.script_name])).toEqual(block.durable_objects.bindings.map((b) => [b.name, b.script_name ?? block.name]))
    }
  })

  it("sets its own observability in every environment", () => {
    for (const block of Object.values(front.env)) expect(block.observability).toBeDefined()
  })

  it("owns the public hostnames, and the API Worker names none", () => {
    expect(api.routes).toBeUndefined()
    for (const block of Object.values(api.env)) expect(block.routes).toBeUndefined()
    expect(front.env.production!.routes).toEqual([{ pattern: "cloud-api.cmux.dev", custom_domain: true }])
    expect(front.env.staging!.routes).toEqual([{ pattern: "cloud-api-staging.cmux.dev", custom_domain: true }])
    for (const [env, block] of Object.entries(front.env)) expect(block.routes).toEqual(FRONT_ROUTES[env])
  })

  it("refuses a wrangler.jsonc that gives the API Worker a hostname again", () => {
    const text = readFileSync(join(dir, "wrangler.jsonc"), "utf8").replace('"production": {', '"production": {\n      "routes": [{ "pattern": "cloud-api.cmux.dev", "custom_domain": true }],')
    expect(() => frontConfig(text)).toThrow(/front Worker/)
  })
})
