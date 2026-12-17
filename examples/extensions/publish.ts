#!/usr/bin/env bun
// Lays out the example extensions so each one installs from its GitHub folder link. `cmux ext add`
// never builds a fetched extension (a build would run a stranger's tooling), so a folder installs
// only when its manifest's `runtime.main` is there. The SDK examples' dist/ is build output and is
// never committed on feat-cmux-next (scripts/ci/generated-files.json, "don't commit generatable
// files"), so their GitHub folders on that branch cannot install. The publish workflow
// (.github/workflows/publish-extension-examples.yml) builds them (build.ts), runs this to copy
// every example with its built script to OUT/examples/extensions/, and commits OUT to the
// `extension-examples` branch: the links in README.md point there.
//
// Usage: bun examples/extensions/publish.ts OUT          copy into OUT, then check what git commits of OUT
//        bun examples/extensions/publish.ts --check DIR  check a tree (a published branch, an archive)
// The check fails (exit 1) when an example's runtime.main is missing, or when DIR has no examples.
// OUT is checked as `git add -A` stages it (the workflow commits exactly that), not as it is on
// disk: a file git leaves out (an ignore rule) is a file the branch does not have.
import { cpSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { basename, join } from "node:path"

const here = import.meta.dir
const MANIFESTS = ["cmux-app.json", "cmux-app.v2.json"]

/** The example folders under `root` (a folder with a manifest), sorted. */
function examples(root: string): string[] {
  return readdirSync(root)
    .filter((name) => statSync(join(root, name)).isDirectory() && MANIFESTS.some((m) => existsSync(join(root, name, m))))
    .sort()
}

/** Each example under `root` whose manifest names a `runtime.main` the folder lacks. */
export function missingMains(root: string): string[] {
  const missing: string[] = []
  for (const name of examples(root)) {
    const file = MANIFESTS.find((m) => existsSync(join(root, name, m)))!
    const main = JSON.parse(readFileSync(join(root, name, file), "utf8"))?.runtime?.main
    // A web-only extension (its pane is its own page) has no script to run.
    if (typeof main === "string" && !existsSync(join(root, name, main))) missing.push(`${name}: ${main} is missing`)
  }
  return missing
}

function check(root: string): number {
  if (!existsSync(root) || examples(root).length === 0) {
    console.error(`${root}: no example extensions here`)
    return 1
  }
  const missing = missingMains(root)
  for (const line of missing) console.error(line)
  if (missing.length > 0) {
    console.error("an extension added from its GitHub link is never built: build them (bun examples/extensions/build.ts) first")
    return 1
  }
  console.log(`${examples(root).length} examples install from their folder`)
  return 0
}

/** Copies every example folder and the README into `out/examples/extensions`: without
 * node_modules, and without the folders' .gitignore files, which keep dist/ out of git (here dist/
 * is what the branch is for). */
function layout(out: string): string {
  const target = join(out, "examples/extensions")
  rmSync(target, { recursive: true, force: true })
  mkdirSync(target, { recursive: true })
  for (const name of readdirSync(here).filter((n) => statSync(join(here, n)).isDirectory())) {
    cpSync(join(here, name), join(target, name), {
      recursive: true,
      filter: (path) => !["node_modules", ".gitignore"].includes(basename(path)),
    })
  }
  cpSync(join(here, "README.md"), join(target, "README.md"))
  writeFileSync(
    join(out, "README.md"),
    "# cmux example extensions, built\n\n" +
      "Each folder in `examples/extensions/` with its built `dist/main.js`, so it installs from its GitHub link:\n\n" +
      "    cmux ext add https://github.com/manaflow-ai/cmux/tree/extension-examples/examples/extensions/weather\n\n" +
      "The publish workflow writes this branch from `feat-cmux-next` (`examples/extensions/publish.ts`); change the examples there.\n",
  )
  return target
}

function git(args: string[], cwd: string): string {
  const run = Bun.spawnSync(["git", ...args], { cwd, stderr: "inherit" })
  if (run.exitCode !== 0) throw new Error(`git ${args.join(" ")} failed in ${cwd}`)
  return run.stdout.toString().trim()
}

/** `out` as the publish workflow commits it: staged with `git add -A` in a repository at `out`,
 * then written out from that tree. Returns the folder that holds the examples. */
function committedView(out: string): string {
  if (!existsSync(join(out, ".git"))) git(["init", "-q"], out)
  git(["add", "-A"], out)
  const tree = git(["write-tree"], out)
  const view = mkdtempSync(join(tmpdir(), "extension-examples-"))
  try {
    const archive = Bun.spawnSync(["git", "archive", "--format=tar", tree], { cwd: out })
    if (archive.exitCode !== 0) throw new Error("git archive failed")
    writeFileSync(join(view, "tree.tar"), archive.stdout)
    if (Bun.spawnSync(["tar", "-xf", "tree.tar"], { cwd: view }).exitCode !== 0) throw new Error("tar failed")
    rmSync(join(view, "tree.tar"))
  } catch (error) {
    rmSync(view, { recursive: true, force: true })
    throw error
  }
  return join(view, "examples/extensions")
}

if (import.meta.main) {
  const args = process.argv.slice(2)
  if (args[0] === "--check" && args[1]) process.exit(check(args[1]))
  if (args.length === 1 && !args[0]!.startsWith("-")) {
    layout(args[0]!)
    const view = committedView(args[0]!)
    const status = check(view)
    rmSync(join(view, "../.."), { recursive: true, force: true })
    process.exit(status)
  }
  console.error("usage: bun examples/extensions/publish.ts OUT | --check DIR")
  process.exit(2)
}
