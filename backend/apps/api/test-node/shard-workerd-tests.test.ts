import { describe, expect, it } from "vitest"
import { spawnSync } from "node:child_process"
import { readFileSync, readdirSync } from "node:fs"
import { dirname, join, relative, resolve } from "node:path"
import { fileURLToPath } from "node:url"

const apiRoot = resolve(dirname(fileURLToPath(import.meta.url)), "..")
const shardScript = join(apiRoot, "scripts", "shard-workerd-tests.py")
const timingsPath = join(apiRoot, "shard-timings.json")

function collectTestFiles(dir: string, acc: string[] = []): string[] {
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    const full = join(dir, entry.name)
    if (entry.isDirectory()) {
      collectTestFiles(full, acc)
    } else if (entry.isFile() && entry.name.endsWith(".test.ts")) {
      acc.push(relative(apiRoot, full).replaceAll("\\", "/"))
    }
  }
  return acc.sort()
}

function runSharder(
  shard: string,
  extraArgs: string[] = [],
  stdinFiles?: string[],
): { status: number; files: string[]; stderr: string } {
  const args = [shardScript, "--shard", shard, "--root", apiRoot, "--nul", "--stats", ...extraArgs]
  if (stdinFiles) {
    args.push("--from-stdin")
  }
  const res = spawnSync("python3", args, {
    encoding: "utf-8",
    ...(stdinFiles ? { input: stdinFiles.map((f) => `${f}\0`).join("") } : {}),
  })
  const stdout = typeof res.stdout === "string" ? res.stdout : ""
  const stderr = typeof res.stderr === "string" ? res.stderr : ""
  return {
    status: res.status ?? 1,
    files: stdout.split("\0").filter(Boolean),
    stderr,
  }
}

describe("shard-workerd-tests.py (KK-LDM / Graham LPT)", () => {
  it("loads a valid shard-timings.json manifest", () => {
    const manifest = JSON.parse(readFileSync(timingsPath, "utf-8")) as {
      per_file_overhead_s: number
      durations: Record<string, number>
    }
    expect(manifest.per_file_overhead_s).toBeGreaterThan(0)
    const entries = Object.entries(manifest.durations)
    expect(entries.length).toBeGreaterThan(200)
    for (const [file, seconds] of entries) {
      expect(file.startsWith("test/")).toBe(true)
      expect(seconds).toBeGreaterThan(0)
      expect(seconds).toBeLessThan(86400)
    }
  })

  it("forms an exact disjoint complete cover of all real workerd test files across m=4, 12, 16", () => {
    const allFiles = collectTestFiles(join(apiRoot, "test"))
    expect(allFiles.length).toBeGreaterThan(200)

    for (const count of [4, 12, 16]) {
      const seen = new Set<string>()
      const covered: string[] = []
      for (let i = 1; i <= count; i++) {
        const res = runSharder(`${i}/${count}`)
        expect(res.status).toBe(0)
        expect(res.files.length).toBeGreaterThan(0)
        for (const f of res.files) {
          expect(seen.has(f)).toBe(false)
          seen.add(f)
          covered.push(f)
        }
      }
      expect(covered.sort()).toEqual(allFiles)
    }
  })

  it("balances composite worker load across 12 shards within 1% of ideal mean and orders longest-first", () => {
    const manifest = JSON.parse(readFileSync(timingsPath, "utf-8")) as {
      per_file_overhead_s: number
      durations: Record<string, number>
    }
    const files = Object.keys(manifest.durations).sort()
    const loads: number[] = []
    for (let i = 1; i <= 12; i++) {
      const res = runSharder(`${i}/12`, [], files)
      expect(res.status).toBe(0)
      let prev = Infinity
      let total = 0
      for (const f of res.files) {
        const d = manifest.durations[f]
        expect(d).toBeDefined()
        if (d === undefined) continue
        expect(d).toBeLessThanOrEqual(prev)
        prev = d
        total += d + manifest.per_file_overhead_s
      }
      loads.push(total)
    }
    const makespan = Math.max(...loads)
    const mean = loads.reduce((a, b) => a + b, 0) / loads.length
    expect(makespan / mean).toBeLessThan(1.01)
  })

  it("places brand-new unmeasured files via stable hash without reshuffling existing shards", () => {
    const allFiles = collectTestFiles(join(apiRoot, "test"))
    const base = Array.from({ length: 12 }, (_, idx) => new Set(runSharder(`${idx + 1}/12`, [], allFiles).files))
    const synthetic = "test/__synthetic_unmeasured_workerd__.test.ts"
    const extended = [...allFiles, synthetic]
    let placed = 0
    for (let i = 1; i <= 12; i++) {
      const next = new Set(runSharder(`${i}/12`, [], extended).files)
      const baseShard = base[i - 1]
      expect(baseShard).toBeDefined()
      for (const f of baseShard ?? []) {
        expect(next.has(f)).toBe(true)
      }
      if (next.has(synthetic)) placed += 1
    }
    expect(placed).toBe(1)
  })

  it("rejects malformed shard selectors cleanly", () => {
    for (const bad of ["0/12", "13/12", "1/0", "bad", "5"]) {
      expect(runSharder(bad).status).toBe(2)
    }
  })
})
