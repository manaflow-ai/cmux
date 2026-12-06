#!/usr/bin/env bun
// Writes catalog.json from src/plugin.ts (the one definition), or with --check fails when the
// committed file differs. Usage: bun examples/extensions/text-stats/gen-catalog.ts [--check]
import { readFileSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { catalogFragment } from "cmux-extension-sdk/tools"
import { plugin } from "./src/plugin.ts"

const file = join(import.meta.dir, "catalog.json")
const text = `${JSON.stringify(catalogFragment(plugin), null, 2)}\n`
if (process.argv.includes("--check")) {
  if (readFileSync(file, "utf8") !== text) {
    console.error(`${file} is stale: run bun ${import.meta.path}`)
    process.exit(1)
  }
  console.log("catalog.json: up to date")
} else {
  writeFileSync(file, text)
}
