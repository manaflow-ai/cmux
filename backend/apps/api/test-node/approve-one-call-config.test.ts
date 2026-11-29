import { readFileSync } from "node:fs"
import { join } from "node:path"
import { describe, expect, it } from "vitest"
import type { Principal } from "@cmux/ownership"
import { approveInOneCall, type ApproveDeps } from "../src/integrations/approve-one-call.ts"

/** JSONC to JSON: drops comments outside strings (wrangler.jsonc has no trailing commas). */
const stripComments = (text: string): string => {
  let out = ""
  for (let i = 0; i < text.length; i++) {
    const c = text[i]!
    if (c === '"') {
      let j = i + 1
      while (j < text.length && text[j] !== '"') j += text[j] === "\\" ? 2 : 1
      out += text.slice(i, j + 1)
      i = j
    } else if (c === "/" && text[i + 1] === "/") {
      while (i < text.length && text[i] !== "\n") i++
      out += "\n"
    } else out += c
  }
  return out
}

const envs = (JSON.parse(stripComments(readFileSync(join(__dirname, "../wrangler.jsonc"), "utf8"))) as {
  env: Record<string, { vars?: Record<string, string> }>
}).env

/**
 * The one-call approve answers in every deployed Worker, production too: without it a production Cloud create's
 * approval paid the three-call path plus a same-key create retry (production app-chat probe run 46235875937,
 * 2026-11-29: machine.approve 2484 ms, then machine.create.relay 412 ms again; staging, flag on, had no retry).
 */
describe("CLOUD_APPROVE_ONE_CALL", () => {
  it.each(["development", "staging", "production"])("is on in %s", (name) => {
    expect(envs[name]?.vars?.CLOUD_APPROVE_ONE_CALL).toBe("1")
  })

  it("turning it on grants nothing: an install still cannot answer an approval, only the person's own session", async () => {
    const calls: Array<string> = []
    const deps: ApproveDeps = {
      route: async (p) => (calls.push("route"), { reader: p, owner: "cloud:CloudDO" }),
      read: async () => (calls.push("read"), { ok: true, value: {} }),
      item: async () => (calls.push("item"), { open: "fi_1" }),
      answer: async () => (calls.push("answer"), { ok: true }),
      run: async () => (calls.push("run"), { ok: true, value: {} }),
      now: () => 0,
    }
    const install: Principal = { identity: "inst_mac", kind: "install", user: "user_1", team: "team_1", install: "inst_mac" }
    const r = await approveInOneCall(deps, install, { request: `apr_${"a".repeat(32)}`, op: "cloud.machine.create", params: {}, team: "team_1" }, "k")
    expect(r).toMatchObject({ ok: false, code: "auth.forbidden" })
    expect(calls).not.toContain("answer")
    expect(calls).not.toContain("run")
  })
})
