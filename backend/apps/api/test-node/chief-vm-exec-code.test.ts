import { spawnSync } from "node:child_process"
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { fileURLToPath } from "node:url"
import { afterAll, beforeAll, describe, expect, it } from "vitest"
import { shellQuote } from "../src/cloud-acpmux-guest.ts"
import { withLoginProfile } from "../src/guest-login-profile.ts"

/**
 * `chief-vm exec` exits with its command's own code, whatever the sandbox's `~/.bash_logout` does, and
 * nothing else about the shell changes. The real client runs; a stand-in for the turn's runner runs the
 * command it is sent in real bash with Ubuntu's own files. A login shell (what exec used to be) in a home
 * without a logout file is the reference. More of the shell: automation-step-exit-code.test.ts, same text.
 */

const CLIENT = fileURLToPath(new URL("../../../chief-cc/image/chief-vm.mjs", import.meta.url).href)
const SKEL = "/etc/skel"

let root = ""
let runner = ""
let homes = 0

beforeAll(() => {
  root = mkdtempSync(join(tmpdir(), "chief-vm-exec-"))
  runner = join(root, "runner.mjs")
  // Answers the client's one call as the turn's runner does, and keeps the command it was sent.
  writeFileSync(
    runner,
    `import { spawnSync } from "node:child_process"
import { writeFileSync } from "node:fs"
globalThis.fetch = async (_url, init) => {
  const req = JSON.parse(init.body)
  writeFileSync(process.env.SENT, JSON.stringify(req))
  const r = spawnSync("/bin/sh", ["-c", req.command], { input: Buffer.from(req.stdin ?? "", "base64"), encoding: "utf8", env: { PATH: "/usr/local/bin:/usr/bin:/bin", HOME: process.env.SANDBOX_HOME, ...req.env } })
  return Response.json({ exit: r.status, stdout: r.stdout, stderr: r.stderr })
}
`
  )
})

afterAll(() => rmSync(root, { recursive: true, force: true }))

const home = (files: Record<string, string>): string => {
  const dir = join(root, `home-${homes++}`)
  mkdirSync(dir)
  for (const [name, text] of Object.entries(files)) writeFileSync(join(dir, name), text)
  return dir
}

const plain = (dir: string, r: { status: number | null; stdout: string; stderr: string }) => ({
  code: r.status,
  stdout: r.stdout.replaceAll(dir, "~"),
  stderr: r.stderr.replaceAll(dir, "~").replace(/\bline \d+/g, "line N")
})

/** `chief-vm exec vm-1 ARGS` in a sandbox with `files` in its home. */
const exec = (args: ReadonlyArray<string>, files: Record<string, string>, input = "") => {
  const dir = home(files)
  const sent = join(dir, "..", `sent-${homes}`)
  const r = spawnSync(process.execPath, ["--import", runner, CLIENT, "exec", "vm-1", ...args], { input, encoding: "utf8", timeout: 20_000, env: { PATH: process.env.PATH, SENT: sent, SANDBOX_HOME: dir } })
  return { ...plain(dir, r), command: (JSON.parse(readFileSync(sent, "utf8")) as { command: string }).command }
}

/** The same text in the login shell exec used to be. */
const loginShell = (text: string, files: Record<string, string>, input = "") => {
  const dir = home(files)
  return plain(dir, spawnSync("/bin/sh", ["-c", `bash -lc ${shellQuote(text)}`], { input, encoding: "utf8", timeout: 20_000, env: { PATH: "/usr/local/bin:/usr/bin:/bin", HOME: dir } }))
}

const skel = (name: string) => readFileSync(join(SKEL, name), "utf8")

describe.runIf(process.platform === "linux")("chief-vm exec's exit code, on Ubuntu's own bash and files", { timeout: 60_000 }, () => {
  it("runs on Ubuntu, with its logout file, which turned every code into 1", () => {
    expect(readFileSync("/etc/os-release", "utf8")).toMatch(/^ID=ubuntu$/m)
    expect(existsSync(join(SKEL, ".bash_logout"))).toBe(true)
    const files = { ".profile": skel(".profile"), ".bashrc": skel(".bashrc"), ".bash_logout": skel(".bash_logout") }
    const texts = ["set -e; exit 0", "set -e; exit 3", "set -e; exit 42"]
    expect(texts.map((t) => loginShell(t, files).code)).toEqual([1, 1, 1])
    expect(texts.map((t) => exec(["--", t], files).code)).toEqual([0, 3, 42])
  })

  it("sends the same shell text as an automation step", () => {
    expect(exec(["--", "echo 'one'\nexit 3"], {}).command).toBe(withLoginProfile("echo 'one'\nexit 3"))
  })

  const profile = "echo profile\nplain=unexported\nexport EDITOR=vi\ngreet() { echo \"hello $1\"; return 6; }\n"
  it.each<[string, string, Record<string, string>]>([
    ["a function, a variable and stdin", 'echo "$plain|$EDITOR"; cat; greet you', { ".profile": profile }],
    ["Ubuntu's own profile, whose ~/.bashrc returns early", "echo command; exit 3", { ".profile": existsSync(SKEL) ? skel(".profile") : "", ".bashrc": `${existsSync(SKEL) ? skel(".bashrc") : ""}\necho no\n` }],
    ["a profile that returns early with an error", "echo command; exit 3", { ".profile": "echo profile\nreturn 5\necho no\n" }],
    ["a profile that fails", "echo command; exit 3", { ".profile": "echo profile\nnosuchcommand\nfalse\n" }],
    ["a profile that calls exit", "echo command; exit 3", { ".profile": "echo profile\nexit 9\n" }],
    ["~/.bash_profile before the others", "echo command; exit 3", { ".bash_profile": "echo first\n", ".profile": "echo no\n" }],
    ["a syntax error", "echo ran\nif", { ".profile": profile }],
    ["quotes and line breaks", `printf '%s\\n' "it's" 'a "b"' \\\n  "\\$HOME"\nexit 2`, { ".profile": profile }],
    ["a kill of its own shell", "kill -TERM $$; echo no", { ".profile": profile }],
    ["traps", "trap 'echo stopped; exit 1' TERM; trap 'echo bye' EXIT; kill -TERM $$; echo no", { ".profile": profile }],
    ["an unknown command", "nosuchcommand", { ".profile": profile }]
  ])("the same as a login shell without a logout file: %s", (_name, text, files) => {
    const want = loginShell(text, files, "the input\n")
    for (const logout of [undefined, skel(".bash_logout"), "false\n", "exit 7\n"]) {
      const { command: _command, ...got } = exec(["--stdin", "-", "--", text], { ...files, ...(logout === undefined ? {} : { ".bash_logout": logout }) }, "the input\n")
      expect(got, `logout file: ${logout ?? "none"}`).toEqual(want)
    }
  })

  it("several words stay one command each, and --env reaches it", () => {
    const r = exec(["--env", "A_NAME=two words", "--", "sh", "-c", 'printf "%s|" "$A_NAME" "$@"; exit 4', "sh", "a b", "it's"], { ".bash_logout": "false\n" })
    expect(r).toMatchObject({ code: 4, stdout: "two words|a b|it's|" })
  })
})
