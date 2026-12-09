/**
 * `prod-promote.ts do-tags`: the promote's G3 run before merge (hq#44000). cmux#68122 added DO tag v23 with no
 * production-approvals.json entry; it merged green and production held at G3 for hours (hosted#1677). This proves
 * the pull request check is red for that shape and green once the approval is in the same tree.
 * A temp git repository stands in for the base branch; nothing reaches Cloudflare or GitHub.
 */
import { afterAll, beforeAll, describe, expect, it } from "bun:test"
import { execFileSync } from "node:child_process"
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { doMigrationGate, main, productionEnv, type Approvals } from "../prod-promote.ts"

type Mig = { tag: string; new_sqlite_classes?: Array<string>; deleted_classes?: Array<string> }
const wrangler = (migs: Array<Mig>) => `// production config\n${JSON.stringify({ name: "cmux-api", env: { production: { vars: {}, migrations: migs } } }, null, 2)}\n`
const add = (tag: string): Mig => ({ tag, new_sqlite_classes: [`Class_${tag}`] })
const approvals = (tags: Record<string, { reviewer: string; lawrence?: boolean }>): Approvals => ({ required_secrets: [], guarded_vars: {}, do_tags: tags })

describe("do-tags gate (doMigrationGate over the base branch)", () => {
  const base = productionEnv(wrangler([add("v1"), add("v22")]))
  it("red: the tree adds a tag with no do_tags entry (the v23 / cmux#68122 shape)", () => {
    const r = doMigrationGate(base, productionEnv(wrangler([add("v1"), add("v22"), add("v23")])), approvals({ v22: { reviewer: "r" } }))
    expect(r.added).toEqual(["v23"])
    expect(r.refused).toEqual([expect.stringContaining("v23: no reviewed approval")])
  })
  it("green: the same tag with its approval in the same tree", () => {
    const r = doMigrationGate(base, productionEnv(wrangler([add("v1"), add("v22"), add("v23")])), approvals({ v23: { reviewer: "r" } }))
    expect(r).toEqual({ added: ["v23"], refused: [] })
  })
  it("tags the base already has need no entry here (v1 predates the approvals file)", () => {
    expect(doMigrationGate(base, base, approvals({})).refused).toEqual([])
  })
  it("red: a delete without lawrence: true", () => {
    const r = doMigrationGate(base, productionEnv(wrangler([add("v1"), add("v22"), { tag: "v23", deleted_classes: ["Class_v1"] }])), approvals({ v23: { reviewer: "r" } }))
    expect(r.refused).toEqual([expect.stringContaining("needs lawrence: true")])
  })
  it("red: the tree changes a tag the base has", () => {
    const r = doMigrationGate(base, productionEnv(wrangler([add("v1"), { tag: "v22", new_sqlite_classes: ["Other"] }])), approvals({}))
    expect(r.refused).toEqual([expect.stringContaining("v22: production has it")])
  })
})

describe("prod-promote.ts do-tags (CLI, as backend.yml's test job runs it)", () => {
  const cwd = process.cwd()
  let root = ""
  let baseSha = ""
  const write = (rel: string, text: string) => writeFileSync(join(root, rel), text)
  beforeAll(() => {
    root = mkdtempSync(join(tmpdir(), "prod-promote-do-tags-"))
    const gitEnv = Object.fromEntries(Object.entries(process.env).filter(([k]) => !k.startsWith("GIT_")))
    const git = (...args: Array<string>) =>
      execFileSync("git", ["-c", "user.name=test", "-c", "user.email=test@example.invalid", ...args], { cwd: root, env: gitEnv, encoding: "utf8" }).trim()
    git("init", "-q")
    mkdirSync(join(root, "backend/apps/api"), { recursive: true })
    write("backend/apps/api/wrangler.jsonc", wrangler([add("v1"), add("v22")]))
    git("add", "-A")
    // Plumbing, not `git commit`: no hooks run, so none need turning off.
    baseSha = git("commit-tree", git("write-tree"), "-m", "base")
    process.chdir(root)
  })
  afterAll(() => {
    process.chdir(cwd)
    rmSync(root, { recursive: true, force: true })
  })

  it("exit 1 when the pull request adds v23 without an approval, 0 once it adds one", async () => {
    write("backend/apps/api/wrangler.jsonc", wrangler([add("v1"), add("v22"), add("v23")]))
    write("approvals.json", JSON.stringify(approvals({ v22: { reviewer: "r" } })))
    expect(await main(["do-tags", "--base", baseSha, "--approvals", "approvals.json"])).toBe(1)
    write("approvals.json", JSON.stringify(approvals({ v22: { reviewer: "r" }, v23: { reviewer: "r" } })))
    expect(await main(["do-tags", "--base", baseSha, "--approvals", "approvals.json"])).toBe(0)
  })
  it("exit 0 when the tree adds no tag", async () => {
    write("backend/apps/api/wrangler.jsonc", wrangler([add("v1"), add("v22")]))
    expect(await main(["do-tags", "--base", baseSha, "--approvals", "approvals.json"])).toBe(0)
  })
  it("exit 2 without --base", async () => {
    expect(await main(["do-tags"])).toBe(2)
  })
})
