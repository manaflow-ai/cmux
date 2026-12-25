// One tool definition, two hosts (plans/cmux-next/plugins-DESIGN.md): the text-stats example's
// packed script runs in the app runtime the Mac's host loads, and the same module answers MCP the
// way the Cloud tool server calls it. Both read examples/extensions/text-stats/src/plugin.ts.
import { describe, expect, test } from "bun:test"
import { readFileSync } from "node:fs"
import { join } from "node:path"
import { callMcpTool, catalogFragment, checkInput, mcpTools } from "../../../cmux-extension-sdk/typescript/src/tools.ts"
import { pack } from "../../tools/pack.ts"
import { plugin } from "../../../../../examples/extensions/text-stats/src/plugin.ts"
import { FakeHost } from "./fake-host.ts"

const dir = join(import.meta.dir, "../../../../../examples/extensions/text-stats")

const settle = async (host: FakeHost, cb: number) => {
  for (let i = 0; i < 50 && !host.commandResults.has(cb); i++) await new Promise((r) => setTimeout(r, 0))
  return host.commandResults.get(cb)
}

describe("text-stats on the Mac's app runtime", async () => {
  const host = new FakeHost(await pack(dir), { app: { id: "local/text-stats", version: "0.1.0" }, apiVersion: "1.0.0" })

  test("the committed catalog is the one the definition makes", () => {
    expect(JSON.parse(readFileSync(join(dir, "catalog.json"), "utf8"))).toEqual(catalogFragment(plugin))
  })

  test("count runs from its catalog export", async () => {
    host.runCommand("tool_count", { text: "Hello big world\nok" }, 1)
    expect(await settle(host, 1)).toEqual({ ok: true, body: { value: { words: 4, lines: 2, characters: 18 } } })
  })

  test("input is checked before the tool runs", async () => {
    host.runCommand("tool_count", { text: 3 }, 2)
    const result = await settle(host, 2)
    expect(result?.ok).toBe(false)
    expect(result?.body.code).toBe("input.invalid")
  })

  test("the palette action calls host ops through the context", async () => {
    host.handlers["workspace.list"] = () => ({ ok: true, body: { value: [{ name: "cmux next" }, { name: "plugins design doc" }] } })
    host.handlers["notification.create"] = (params) => ({ ok: true, body: { value: params } })
    host.runCommand("tool_workspace_words", {}, 3, { gesture: "g1" })
    expect(await settle(host, 3)).toEqual({ ok: true, body: { value: { words: 5, lines: 2, characters: 28, workspaces: 2 } } })
    expect(host.calls.find((c) => c.name === "notification.create")?.params.body).toBe("5 words in 2 workspace titles")
  })
})

describe("text-stats as a Cloud MCP tool", () => {
  const cloud = { host: "cloud" as const, origin: "agent" as const, call: () => Promise.reject(new Error("no host ops in this test")) }

  test("Cloud lists only the tools that can run there", () => {
    expect(mcpTools(plugin, "cloud").map((t) => t.name)).toEqual(["local_text_stats_count"])
    expect(mcpTools(plugin, "mac").map((t) => t.name)).toEqual(["local_text_stats_count"])
  })

  test("a call runs the same definition", async () => {
    expect(await callMcpTool(plugin, "local_text_stats_count", { text: "a b c" }, cloud)).toEqual({ words: 3, lines: 1, characters: 5 })
  })

  test("inherited names are neither declared properties nor present input", () => {
    const schema = { type: "object" as const, properties: { text: { type: "string" as const } }, required: ["toString"], additionalProperties: false }
    expect(checkInput(schema, { text: "a", constructor: 1, hasOwnProperty: 2 })).toEqual([
      "input.toString: required",
      "input.constructor: not allowed",
      "input.hasOwnProperty: not allowed",
    ])
  })

  test("a Mac-only tool is refused in Cloud however it is named", async () => {
    await expect(callMcpTool(plugin, "local_text_stats_workspace_words", {}, cloud)).rejects.toMatchObject({ code: "apps.op.not_offered" })
  })
})
