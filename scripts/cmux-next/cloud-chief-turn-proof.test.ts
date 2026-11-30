// The Chief turn proof's verdicts: which faults are staging's or the shared credential's (NOT JUDGED, exit 0) and
// which are the code's (FAIL). The quoted lines are the red runs of 2026-11-25. No network and no secret.
import { describe, expect, it } from "bun:test"
import { createHash } from "node:crypto"
import { claudeWrapper, infraFault, judge, madeUpLogin, notJudged, stubRows, stubVerdict, type RunResult } from "./cloud-chief-turn-proof.ts"

const run = (label: string, replies: string[]): RunResult => ({ label, exit: "exit 0", replies, timeout: null, why: "" })

describe("Chief turn proof: infra faults are not judged", () => {
  it("names staging's refusals and resets", () => {
    expect(infraFault('exec: HTTP 503 "vm_unavailable"')).toContain("staging")
    expect(infraFault("ECONNRESET: The socket connection was closed unexpectedly.")).toContain("staging")
    expect(infraFault("The operation timed out. (try 4, 241 s)")).toContain("staging")
    expect(infraFault("create machine: 502 vm_unavailable")).toContain("staging")
    expect(infraFault("still provisioning after 300 s")).toContain("staging")
  })

  it("names the shared credential's limit in the proof's reply", () => {
    const replies = ["(turn failed on claude: You've hit your weekly limit · resets Dec 2, 3am (UTC))"]
    expect(judge("proof", run("proof", replies))).toBe(false)
    expect(infraFault(null, replies)).toContain("shared Claude credential")
  })

  it("does not judge a proof whose exec staging cut, when the resend brought no reply", () => {
    const cut = 'exec: HTTP 503 "vm_unavailable"'
    expect(notJudged(run("control", []), { ...run("proof", []), cut })).toContain("staging")
    expect(notJudged(run("control", []), run("proof", []))).toBeNull()
    expect(notJudged(run("control", []), { ...run("proof", ["(turn failed on claude: not signed in)"]), cut })).toBeNull()
    expect(notJudged(run("control", ["OK"]), { ...run("proof", []), cut })).toBeNull()
    expect(notJudged(run("control", []), run("proof", ["OK"]))).toBeNull()
  })

  it("judges the code's own failures", () => {
    expect(infraFault(null, [])).toBeNull()
    expect(infraFault(null, ["(turn failed on claude: not signed in)"])).toBeNull()
    expect(infraFault("no cmux-tui on the machine: ")).toBeNull()
    expect(infraFault("unpack: exit 2 tar: invalid magic")).toBeNull()
    expect(infraFault("route: exit 5 coderouter.cmux.internal still does not resolve")).toBeNull()
    expect(infraFault("create answered no machine id")).toBeNull()
  })

  it("still passes only the model's own OK", () => {
    expect(judge("proof", run("proof", ["OK"]))).toBe(true)
    expect(judge("control", run("control", []))).toBe(true)
    expect(judge("control", run("control", ["OK"]))).toBe(false)
  })
})

describe("Chief turn proof: the model stub", () => {
  const login = madeUpLogin("ab".repeat(24))
  const sha = createHash("sha256").update(login).digest("hex")
  const turn = (cred: string) => ({ method: "POST", step: 0, tools: ["Bash"], cred_sha256: cred })

  it("makes up a setup-token shaped login", () => {
    expect(login).toMatch(/^sk-ant-oat01-[\x21-\x7e]{19,}$/)
  })

  it("reads only model requests from the stub log", () => {
    const log = [JSON.stringify(turn(sha)), "not json", JSON.stringify({ method: "GET", path: "/__stub/info" }), JSON.stringify({ method: "POST", step: 0, side: true })].join("\n")
    expect(stubRows(log).length).toBe(2)
  })

  it("passes a proof whose turns carry the login and a control that never reached the stub", () => {
    expect(stubVerdict([], [turn(sha)], login).error).toBeNull()
    expect(stubVerdict([{ method: "POST", step: 0, side: true }], [turn(sha)], login).error).toBeNull()
  })

  it("fails a control turn that reached the stub, a proof with another credential, or none", () => {
    expect(stubVerdict([turn(sha)], [turn(sha)], login).error).toContain("control")
    expect(stubVerdict([], [turn("0".repeat(64))], login).error).toContain("did not carry")
    expect(stubVerdict([], [], login).error).toContain("no chat turn")
  })

  it("points only an agent with no base URL at the stub", async () => {
    const dir = (await import("node:fs")).mkdtempSync("/tmp/chief-wrap-")
    const fs = await import("node:fs")
    fs.writeFileSync(`${dir}/real`, "#!/bin/sh\necho \"$ANTHROPIC_BASE_URL\"\n", { mode: 0o755 })
    fs.writeFileSync(`${dir}/claude`, claudeWrapper(`${dir}/real`, 4321, `${dir}/starts.log`), { mode: 0o755 })
    const run = (env: Record<string, string>) => Bun.spawnSync([`${dir}/claude`], { env: { PATH: "/usr/bin:/bin", ...env } }).stdout.toString().trim()
    expect(run({})).toBe("http://127.0.0.1:4321")
    expect(run({ ANTHROPIC_BASE_URL: "https://route.example" })).toBe("https://route.example")
    expect(fs.readFileSync(`${dir}/starts.log`, "utf8")).toBe("start base_url=stub\nstart base_url=inherited\n")
    fs.rmSync(dir, { recursive: true })
  })
})
