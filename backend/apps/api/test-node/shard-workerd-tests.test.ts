import { describe, expect, it } from "vitest"
import { spawn } from "node:child_process"
import { readFileSync, readdirSync } from "node:fs"
import { availableParallelism } from "node:os"
import { dirname, join, relative, resolve } from "node:path"
import { fileURLToPath } from "node:url"

const apiRoot = resolve(dirname(fileURLToPath(import.meta.url)), "..")
const shardScript = join(apiRoot, "scripts", "shard-workerd-tests.py")
const timingsPath = join(apiRoot, "shard-timings.json")

function resolveSharderConcurrency(): number {
  const detected = availableParallelism()
  const rawBudget = process.env.CMUX_CI_CPU_BUDGET?.trim()
  const budget = rawBudget && /^[1-9]\d*$/.test(rawBudget) ? Number.parseInt(rawBudget, 10) : detected
  return Math.max(1, Math.min(detected, budget, 12))
}

const sharderConcurrency = resolveSharderConcurrency()

async function mapWithConcurrency<T, R>(
  items: ReadonlyArray<T>,
  limit: number,
  fn: (item: T) => Promise<R>,
): Promise<R[]> {
  const results = new Array<R>(items.length)
  let next = 0
  const workers = Array.from({ length: Math.min(limit, items.length) }, async () => {
    for (;;) {
      const idx = next++
      if (idx >= items.length) return
      results[idx] = await fn(items[idx]!)
    }
  })
  await Promise.all(workers)
  return results
}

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
): Promise<{ status: number; files: string[]; stderr: string }> {
  const args = [shardScript, "--shard", shard, "--root", apiRoot, "--nul", "--stats", ...extraArgs]
  if (stdinFiles) {
    args.push("--from-stdin")
  }
  return new Promise((resolvePromise, reject) => {
    const child = spawn("python3", args, { stdio: ["pipe", "pipe", "pipe"] })
    const stdoutChunks: Buffer[] = []
    const stderrChunks: Buffer[] = []
    child.stdout.on("data", (chunk: Buffer) => stdoutChunks.push(chunk))
    child.stderr.on("data", (chunk: Buffer) => stderrChunks.push(chunk))
    child.on("error", reject)
    child.on("close", (code) => {
      const stdout = Buffer.concat(stdoutChunks).toString("utf-8")
      const stderr = Buffer.concat(stderrChunks).toString("utf-8")
      resolvePromise({
        status: code ?? 1,
        files: stdout.split("\0").filter(Boolean),
        stderr,
      })
    })
    if (stdinFiles) {
      child.stdin.end(stdinFiles.map((f) => `${f}\0`).join(""))
    } else {
      child.stdin.end()
    }
  })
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

  it("forms an exact disjoint complete cover of all real workerd test files across m=4, 12, 16", async () => {
    const allFiles = collectTestFiles(join(apiRoot, "test"))
    expect(allFiles.length).toBeGreaterThan(200)

    const counts = [4, 12, 16] as const
    const tasks = counts.flatMap((count) =>
      Array.from({ length: count }, (_, idx) => ({ count, shard: `${idx + 1}/${count}` })),
    )
    const outputs = await mapWithConcurrency(tasks, sharderConcurrency, (task) => runSharder(task.shard))

    let offset = 0
    for (const count of counts) {
      const seen = new Set<string>()
      const covered: string[] = []
      for (let i = 0; i < count; i++) {
        const res = outputs[offset + i]!
        expect(res.status).toBe(0)
        expect(res.files.length).toBeGreaterThan(0)
        for (const f of res.files) {
          expect(seen.has(f)).toBe(false)
          seen.add(f)
          covered.push(f)
        }
      }
      expect(covered.sort()).toEqual(allFiles)
      offset += count
    }
  })

  it("balances composite worker load across 12 shards within 1% of ideal mean and orders longest-first", async () => {
    const manifest = JSON.parse(readFileSync(timingsPath, "utf-8")) as {
      per_file_overhead_s: number
      durations: Record<string, number>
    }
    const files = Object.keys(manifest.durations).sort()
    const shards = Array.from({ length: 12 }, (_, idx) => `${idx + 1}/12`)
    const outputs = await mapWithConcurrency(shards, sharderConcurrency, (shard) => runSharder(shard, [], files))
    const loads: number[] = []
    for (const res of outputs) {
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

  it("places brand-new unmeasured files via stable hash without reshuffling existing shards", async () => {
    const allFiles = collectTestFiles(join(apiRoot, "test"))
    const synthetic = "test/__synthetic_unmeasured_workerd__.test.ts"
    const extended = [...allFiles, synthetic]
    const tasks = [
      ...Array.from({ length: 12 }, (_, idx) => ({ shard: `${idx + 1}/12`, files: allFiles })),
      ...Array.from({ length: 12 }, (_, idx) => ({ shard: `${idx + 1}/12`, files: extended })),
    ]
    const outputs = await mapWithConcurrency(tasks, sharderConcurrency, (task) => runSharder(task.shard, [], task.files))
    const base = outputs.slice(0, 12).map((res) => new Set(res.files))
    let placed = 0
    for (let i = 0; i < 12; i++) {
      const next = new Set(outputs[12 + i]!.files)
      const baseShard = base[i]
      expect(baseShard).toBeDefined()
      for (const f of baseShard ?? []) {
        expect(next.has(f)).toBe(true)
      }
      if (next.has(synthetic)) placed += 1
    }
    expect(placed).toBe(1)
  })

  it("rejects malformed shard selectors cleanly", async () => {
    const badSelectors = ["0/12", "13/12", "1/0", "bad", "5"]
    const outputs = await mapWithConcurrency(badSelectors, sharderConcurrency, (bad) => runSharder(bad))
    for (const res of outputs) {
      expect(res.status).toBe(2)
    }
  })
})
