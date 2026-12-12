import { readFileSync } from "node:fs"
import { join } from "node:path"
import { describe, expect, it } from "vitest"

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

type Observability = { enabled?: boolean; redact_query_string?: boolean; logs?: { enabled?: boolean; invocation_logs?: boolean } }
type Block = { name?: string; observability?: Observability }

const config = JSON.parse(stripComments(readFileSync(join(__dirname, "../wrangler.jsonc"), "utf8"))) as Block & {
  env: Record<string, Block>
}

/**
 * cx-dgsp: a Workers invocation log records every request header but Authorization, and the app sends a person's access
 * token in another one (owner.account's x-cmux-account-token, the four account routes of cmux-tui's cmux-cloud-api
 * account.rs; old clients' `bearer.<token>` wire subprotocol). Staging and production turned the invocation log off;
 * development (and every preview, which deploys with development's block) inherited the top level's `{ enabled: true }`
 * and recorded the token on each account call until 12-06. Every block turns it off itself, so a new environment
 * cannot inherit a log that records headers.
 */
describe("invocation logs", () => {
  const blocks: Array<[string, Block]> = [["top level (local)", config], ...Object.entries(config.env)]

  it("cover every deployed environment", () => {
    expect(Object.keys(config.env)).toEqual(expect.arrayContaining(["development", "staging", "production"]))
  })

  it.each(blocks)("are off in %s, which names its own observability", (_name, block) => {
    expect(block.observability, "no observability block: it would inherit, and Cloudflare's default records headers").toBeDefined()
    expect(block.observability?.logs?.invocation_logs).toBe(false)
    expect(block.observability?.redact_query_string).toBe(true)
  })

  it("keep the Worker's own logs on, so turning the header record off loses no console line", () => {
    for (const [, block] of blocks) {
      expect(block.observability?.enabled).toBe(true)
      expect(block.observability?.logs?.enabled).toBe(true)
    }
  })
})
