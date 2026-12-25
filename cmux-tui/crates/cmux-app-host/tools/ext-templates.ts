#!/usr/bin/env bun
// Builds (or with --check verifies) the first `dist/main.js` of every `cmux ext new` template: the packer's build of
// its `src/main.ts` against this checkout's cmux-extension-sdk. A change to the SDK or the packer makes them stale, and
// everyone who starts from a template gets that file. The Rust test every_kind_ships_the_packers_build_of_its_source
// compares the same through `cmux ext`, but not on a change to the SDK alone: ci/steps.d/ext-templates.toml runs this one.
// Usage: bun cmux-tui/crates/cmux-app-host/tools/ext-templates.ts [--check]
import { cpSync, existsSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { pack } from "./pack.ts"

const crates = join(import.meta.dir, "../..")
const templates = join(crates, "cmux-tui/src/cli/ext/templates")
const sdk = join(crates, "cmux-extension-sdk/typescript/src/index.ts")
// scaffold.rs FIRST_BUILD_HEADER.
const header = `// The packer's build of src/main.ts, so this folder loads before bun is installed. \`cmux ext dev\`
// rebuilds it on every save. Do not edit; edit src/main.ts.
`
// Stand-ins the packer reads as plain text, put back after it (scaffold.rs files_for fills the real ones).
const words = { "{{NAME}}": "x-name-x", "{{TITLE}}": "X title x", "{{NS}}": "x_ns_x" }
const fill = (text: string) => Object.entries(words).reduce((t, [mark, word]) => t.replaceAll(mark, word), text)
const unfill = (text: string) => Object.entries(words).reduce((t, [mark, word]) => t.replaceAll(word, mark), text)
const body = (text: string) => text.replace(/^(\/\/.*\n)+/, "").trim()

const check = process.argv.includes("--check")
const kinds = readdirSync(templates).filter((kind) => existsSync(join(templates, kind, "src/main.ts"))).sort()
if (kinds.length === 0) throw new Error(`no templates in ${templates}`)
const stale: string[] = []
for (const kind of kinds) {
  const dir = mkdtempSync(join(tmpdir(), "cmux-ext-template-"))
  try {
    cpSync(join(templates, kind, "src"), join(dir, "src"), { recursive: true })
    const main = join(dir, "src/main.ts")
    writeFileSync(main, fill(readFileSync(main, "utf8")))
    const built = unfill(body(await pack(dir, { sdk })))
    const target = join(templates, kind, "dist/main.js")
    if (existsSync(target) && body(readFileSync(target, "utf8")) === built) continue
    stale.push(kind)
    if (!check) writeFileSync(target, `${header}${built}\n`)
  } finally {
    rmSync(dir, { recursive: true, force: true })
  }
}
if (check && stale.length > 0) {
  console.error(`stale first builds: ${stale.join(", ")}: run bun cmux-tui/crates/cmux-app-host/tools/ext-templates.ts and commit`)
  process.exit(1)
}
console.log(`ext templates: ${kinds.length} ${check ? "current" : `checked, ${stale.length} written`}`)
