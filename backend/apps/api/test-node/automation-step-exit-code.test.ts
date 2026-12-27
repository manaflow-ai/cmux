import { spawnSync } from "node:child_process"
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { afterAll, beforeAll, describe, expect, it } from "vitest"
import { machineStepCommand, machineStepStdin, runMachineStep, type MachineExec, type MachineLikeStep } from "../src/automation-machine.ts"
import { SECRETS_READER } from "../src/automation-secrets-wire.ts"
import { asDaemonUser, layoutSelector, shellQuote } from "../src/cloud-acpmux-guest.ts"
import { failureNotice } from "../src/domains/scheduler-notice.ts"

/**
 * A step's exit code is its command's own, whatever the person's `~/.bash_logout` does, and nothing
 * else about the shell changes. Real bash with Ubuntu's own /etc/profile and /etc/skel files: each
 * command runs as the login shell the step used to be (`before`) and as the step command of today
 * (`now`). A login shell in a home without a logout file is the reference for both.
 */

const VM = "vm_aaaaaaaaaaaaaaaaaaaa"
const CTX = { run: "run_bbbbbbbbbbbbbbbbbbbb", index: 2 }
const SKEL = "/etc/skel"

let root = ""
let bin = ""
let homes = 0

const program = (path: string, body: string) => {
  writeFileSync(path, body)
  chmodSync(path, 0o755)
}

beforeAll(() => {
  root = mkdtempSync(join(tmpdir(), "automation-step-exit-"))
  bin = join(root, "bin")
  mkdirSync(bin)
  // This test's user stands in for the machine's work user, and STEP_HOME for its home. All else is the real thing.
  program(join(bin, "id"), "#!/bin/sh\nexit 0\n")
  program(join(bin, "setpriv"), '#!/bin/sh\nwhile :; do case "$1" in --*) shift;; *) break;; esac; done\ncase "$1" in test|sudo) exit 0;; esac\nexec "$@"\n')
  program(join(bin, "env"), '#!/bin/sh\ncase "$1" in HOME=/home/cmux) shift; home="$STEP_HOME"; unset STEP_HOME; exec /usr/bin/env HOME="$home" "$@";; esac\nexec /usr/bin/env "$@"\n')
})

afterAll(() => rmSync(root, { recursive: true, force: true }))

/** A new home with `files` (name to text). */
const home = (files: Record<string, string>): string => {
  const dir = join(root, `home-${homes++}`)
  mkdirSync(join(dir, ".local", "bin"), { recursive: true })
  for (const [name, text] of Object.entries(files)) writeFileSync(join(dir, name), text)
  return dir
}

/** Ubuntu's own profile files, with `extra` at the end of ~/.profile. */
const ubuntu = (extra = ""): Record<string, string> => ({
  ".profile": `${readFileSync(join(SKEL, ".profile"), "utf8")}\n${extra}`,
  ".bashrc": readFileSync(join(SKEL, ".bashrc"), "utf8")
})

const ran = (command: string, dir: string, stdin: Uint8Array | string | null) => {
  const r = spawnSync("/bin/sh", ["-c", command], {
    encoding: "utf8",
    input: stdin ?? "",
    timeout: 20_000,
    env: { PATH: `${bin}:/usr/local/bin:/usr/bin:/bin`, STEP_HOME: dir }
  })
  // The home's path and the line numbers in bash's own messages are the only parts that may differ.
  const stderr = r.stderr.replaceAll(dir, "~").replace(/\bline \d+/g, "line N")
  return { code: r.status, signal: r.signal, stdout: r.stdout.replaceAll(dir, "~"), stderr }
}

const step = (command: string): MachineLikeStep => ({ type: "machine", machine: VM, command, timeout_seconds: 60 })
/** The step command as it was: the body in `bash -lc`. */
const before = (command: string, secrets = false) =>
  `${layoutSelector()}; ${asDaemonUser(`CMUX_RUN='${CTX.run}' CMUX_STEP=${CTX.index} CMUX_STEP_KEY='step:${CTX.run}:${CTX.index}' bash -lc ${shellQuote(secrets ? `${SECRETS_READER}${command}` : command)}`, { exec: true })}`
const now = (command: string, secrets = false) => machineStepCommand(step(command), CTX, secrets)

const UBUNTU_LOGOUT = "Ubuntu's own"
const LOGOUTS: Record<string, () => Record<string, string>> = {
  none: () => ({}),
  [UBUNTU_LOGOUT]: () => ({ ".bash_logout": readFileSync(join(SKEL, ".bash_logout"), "utf8") }),
  "one that fails": () => ({ ".bash_logout": "false\n" }),
  "one that exits 7": () => ({ ".bash_logout": "exit 7\n" })
}

/** `command` gives the same under every logout file as a login shell gives with none. */
const sameAsLoginShell = (command: string, files: Record<string, string>, stdin: Uint8Array | string | null = "first line\nsecond line\n", secrets = false) => {
  const want = ran(before(command, secrets), home(files), stdin)
  for (const [name, logout] of Object.entries(LOGOUTS)) {
    expect(ran(now(command, secrets), home({ ...files, ...logout() }), stdin), `logout file: ${name}`).toEqual(want)
  }
  return want
}

const PROFILE = `export EDITOR=vi EXPORTED="two words"
plain=unexported
greet() { echo "hello $1"; return 6; }
shopt -s extglob expand_aliases
alias shout="echo LOUD"
umask 027
`

describe.runIf(process.platform === "linux")("the exit code of a machine step, on Ubuntu's own bash and files", { timeout: 60_000 }, () => {
  it("runs on Ubuntu, with its logout file", () => {
    const release = readFileSync("/etc/os-release", "utf8")
    expect(release).toMatch(/^ID=ubuntu$/m)
    for (const f of [".profile", ".bashrc", ".bash_logout"]) expect(existsSync(join(SKEL, f)), f).toBe(true)
    const bash = spawnSync("bash", ["-c", 'echo "$BASH_VERSION"'], { encoding: "utf8" }).stdout.trim()
    console.log(`bash ${bash} on ${/^PRETTY_NAME="?([^"\n]*)/m.exec(release)?.[1]}`)
  })

  it("Ubuntu's logout file turned every code into 1 in the login shell, and does not now", () => {
    const files = { ...ubuntu(), ...LOGOUTS[UBUNTU_LOGOUT]!() }
    const codes = (make: (c: string) => string) => ["set -e; exit 0", "set -e; exit 3", "set -e; exit 42"].map((c) => ran(make(c), home(files), null).code)
    expect(codes(before)).toEqual([1, 1, 1])
    expect(codes(now)).toEqual([0, 3, 42])
  })

  it("a step that ends with 3 says a check failed, not that it crashed", async () => {
    const files = { ...ubuntu(), ...LOGOUTS[UBUNTU_LOGOUT]!() }
    const title = async (make: (c: string) => string) => {
      const port: MachineExec = {
        exec: async (_machine, _command, stdin) => {
          const r = ran(make("set -e; echo 'the check says no' >&2; exit 3"), home(files), stdin)
          return { ok: true, exitCode: r.code ?? -1, stdout: r.stdout, stderr: r.stderr }
        }
      }
      const r = await runMachineStep(port, step("unused"), CTX, null)
      if (r.ok) throw new Error("the step did not fail")
      const notice = failureNotice({ id: CTX.run, automation: "auto_1", state: "failed", error: { code: r.code, message: r.message } } as never, { name: "scout", created_by: "user_1" })
      return (notice?.payload as { title: string }).title
    }
    expect(await title(before)).toBe("scout: crashed")
    expect(await title(now)).toBe("scout: a check failed")
  })

  it.each([
    ["exit 0"], ["exit 3"], ["set -e; exit 0"], ["set -e; exit 3"], ["false"], ["set -e; false; echo no"], ["set -eo pipefail; false | cat; echo no"],
    ["exec sh -c 'exit 5'"], ["sh -c 'kill -9 $$'"], ["nosuchcommand"], ["set -u; echo $nope; echo no"], ["echo ${nope?missing}; echo no"], ["(exit 4)"],
    ["kill -TERM $$; echo no"], ["trap 'echo stopped; exit 1' TERM; kill -TERM $$; echo no"], ["trap 'echo bye' EXIT; exit 4"], ["trap 'echo bye; exit 8' EXIT; exit 4"],
    ["(sleep 0.1; echo late) & wait; exit 0"], ["echo \"$#:$1:$0:$BASH_SUBSHELL:$SHLVL:$-\""], ["pwd; cd /usr; pwd; exit 2"]
  ])("the same as a login shell without a logout file: %s", (command) => {
    sameAsLoginShell(command, ubuntu(PROFILE))
  })

  it("a syntax error, quotes, line breaks and stdin", () => {
    for (const bad of ["if", "echo ran\nfor", "echo \"open", "echo a; )"]) expect(sameAsLoginShell(bad, ubuntu(PROFILE)).code, bad).toBe(2)
    const quoted = sameAsLoginShell(`set -e\nx='single "in" it'\nprintf '%s\\n' "$x" "it's" \\\n  'a  b' "\\$HOME" '$(false)'\ncat <<'END'\n  a 'here' "text" \\\nEND\nexit 3`, ubuntu(PROFILE))
    expect(quoted).toMatchObject({ code: 3, stdout: `single "in" it\nit's\na  b\n$HOME\n$(false)\n  a 'here' "text" \\\n` })
    expect(sameAsLoginShell("set -e; read -r a; echo \"got $a\"; cat; exit 0", ubuntu(PROFILE))).toMatchObject({ code: 0, stdout: "got first line\nsecond line\n" })
    expect(sameAsLoginShell("# only a comment", ubuntu(PROFILE)).code).toBe(0)
  })

  it("the profile's functions, aliases, options and unexported variables are there", () => {
    const r = sameAsLoginShell("echo \"$plain|$EDITOR|$EXPORTED|$(umask)\"\nshout it\necho !(x*) >/dev/null\ngreet you", ubuntu(PROFILE))
    expect(r).toMatchObject({ code: 6, stdout: "unexported|vi|two words|0027\nLOUD it\nhello you\n" })
  })

  it("every variable is the same: names and equality only, no values", () => {
    // What names the process, the time or the shell's own command text.
    const own = ["SHLVL", "_", "RANDOM", "SRANDOM", "SECONDS", "EPOCHSECONDS", "EPOCHREALTIME", "BASHPID", "BASH_EXECUTION_STRING", "BASH_COMMAND", "BASHOPTS", "LINENO", "__v"]
    const vars = (text: string) => new Map(text.split("\u0000").filter(Boolean).map((e) => [e.slice(0, e.indexOf("=")), e.slice(e.indexOf("=") + 1)] as const))
    const differing = (a: Map<string, string>, b: Map<string, string>) => [...new Set([...a.keys(), ...b.keys()])].filter((k) => !own.includes(k) && a.get(k) !== b.get(k)).sort()
    const dir = home({ ...ubuntu(PROFILE), ...LOGOUTS[UBUNTU_LOGOUT]!() })
    const exported = "env -0"
    const all = `for __v in $(compgen -v); do printf '%s=%s\\0' "$__v" "\${!__v-}"; done`
    for (const command of [exported, all]) {
      const [a, b] = [vars(ran(before(command), dir, null).stdout), vars(ran(now(command), dir, null).stdout)]
      expect(a.size).toBeGreaterThan(8)
      expect(["CMUX_RUN", "CMUX_STEP", "CMUX_STEP_KEY", "EDITOR", "HOME", "PATH", "USER"].filter((k) => !b.has(k))).toEqual([])
      expect(differing(a, b)).toEqual([])
      console.log(`${a.size} ${command === exported ? "environment" : "shell"} variables compared, none differs`)
    }
    sameAsLoginShell("declare -F; alias; set -o; shopt | grep -v login_shell; trap; ulimit -a", ubuntu(PROFILE))
  })

  it.each<[string, () => Record<string, string>, string, number]>([
    // Ubuntu's ~/.bashrc returns early in a shell without a prompt, and ~/.profile reads it.
    ["Ubuntu's own, whose ~/.bashrc returns early", () => { const f = ubuntu("echo profile"); return { ...f, ".bashrc": `${f[".bashrc"]}\necho not here` } }, "profile\ncommand\n", 3],
    ["returns early", () => ({ ".profile": "echo profile\nreturn 0\necho no\n" }), "profile\ncommand\n", 3],
    ["returns early with an error", () => ({ ".profile": "echo profile\nreturn 5\necho no\n" }), "profile\ncommand\n", 3],
    ["fails at the end", () => ({ ".profile": "echo profile\nnosuchcommand\nfalse\n" }), "profile\ncommand\n", 3],
    ["has a syntax error", () => ({ ".profile": "echo profile\nif\n" }), "profile\ncommand\n", 3],
    ["fails under its own set -e", () => ({ ".profile": "echo profile\nset -e\nfalse\necho no\n" }), "profile\n", 1],
    ["calls exit 0", () => ({ ".profile": "echo profile\nexit 0\n" }), "profile\n", 0],
    ["calls exit 9", () => ({ ".profile": "echo profile\nexit 9\n" }), "profile\n", 9],
    ["sets set -u", () => ({ ".profile": "echo profile\nset -u\n" }), "profile\ncommand\n", 3],
    ["sets an EXIT trap", () => ({ ".profile": "echo profile\ntrap 'echo bye' EXIT\n" }), "profile\ncommand\nbye\n", 3],
    ["sets BASH_ENV", () => ({ ".profile": "echo profile\nexport BASH_ENV=~/env\n", env: "echo env\n" }), "profile\nenv\ncommand\n", 3],
    ["is ~/.bash_profile, before the others", () => ({ ".bash_profile": "echo first\n", ".bash_login": "echo no\n", ".profile": "echo no\n" }), "first\ncommand\n", 3],
    ["is ~/.bash_login, before ~/.profile", () => ({ ".bash_login": "echo second\n", ".profile": "echo no\n" }), "second\ncommand\n", 3],
    ["is missing", () => ({}), "command\n", 3]
  ])("a profile that %s", (_name, files, stdout, code) => {
    expect(sameAsLoginShell("echo command; exit 3", files())).toMatchObject({ stdout, code })
  })

  it("a step with secrets: they reach the command, stdin stays whole, and the code is its own", () => {
    const secrets = { A_TOKEN: "made-up-1234", A_KEY: "made up\n'quoted' \"$(false)\" `x`\n" }
    const command = "set -e; printf '%s|%s|' \"$A_TOKEN\" \"$A_KEY\"; cat; exit 3"
    const stdin = machineStepStdin(step(command), "the input\n", secrets)
    expect(sameAsLoginShell(command, ubuntu(PROFILE), stdin, true)).toMatchObject({ code: 3, stdout: `${secrets.A_TOKEN}|${secrets.A_KEY}|the input\n` })
    expect(now(command, true)).not.toContain("made-up")
  })

  it("an agent step runs acpmux from ~/.local/bin with the prompt, and its code is the step's", () => {
    const agent: MachineLikeStep = { type: "agent", machine: VM, harness: "codex", prompt: "Say 'hi'\nto $USER", timeout_seconds: 60 }
    const dir = home({ ...ubuntu(), ...LOGOUTS[UBUNTU_LOGOUT]!() })
    program(join(dir, ".local", "bin", "acpmux"), "#!/bin/sh\nfor a; do last=$a; done\nprintf '%s' \"$last\"\nexit 3\n")
    expect(ran(machineStepCommand(agent, CTX), dir, machineStepStdin(agent, null))).toMatchObject({ code: 3, stdout: agent.prompt })
  })

  it("the known differences from a login shell", () => {
    const pair = (command: string, files = ubuntu()) => [ran(before(command), home(files), null), ran(now(command), home(files), null)] as const
    expect(pair("shopt -q login_shell").map((r) => r.code)).toEqual([0, 1])
    expect(pair("logout 4").map((r) => r.code)).toEqual([4, 1])
    // A profile that turns set -e on and whose last check is false: the command does not start.
    expect(pair("echo command", { ".profile": "set -e\n[ -e /nope ] && echo no\n" }).map((r) => r.stdout)).toEqual(["command\n", ""])
  })
})
