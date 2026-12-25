import { expect, test } from "bun:test";
import { spawn } from "node:child_process";
import { readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

const webRoot = fileURLToPath(new URL("..", import.meta.url));
const shardScript = join(webRoot, "scripts", "shard-tests.py");
const timingsPath = join(webRoot, "scripts", "test-durations.json");
const TEST_FILE_RE =
  /(\.test|_test|\.spec|_spec)\.(js|jsx|ts|tsx|mjs|cjs|mts|cts)$/;

async function runSharder(
  files: string[],
  shard: string,
  timings: string | null = timingsPath,
): Promise<{ status: number; files: string[]; stderr: string }> {
  const args = [shardScript, "--shard", shard, "--nul", "--stats"];
  if (timings !== null) {
    args.push("--timings", timings);
  }
  const input = Buffer.from(files.map((f) => `${f}\0`).join(""), "utf-8");
  return await new Promise((resolve, reject) => {
    const child = spawn("python3", args, { stdio: ["pipe", "pipe", "pipe"] });
    const stdoutChunks: Buffer[] = [];
    const stderrChunks: Buffer[] = [];
    child.stdout.on("data", (chunk: Buffer) => stdoutChunks.push(chunk));
    child.stderr.on("data", (chunk: Buffer) => stderrChunks.push(chunk));
    child.on("error", reject);
    child.on("close", (code) => {
      const stdout = Buffer.concat(stdoutChunks).toString("utf-8");
      const stderr = Buffer.concat(stderrChunks).toString("utf-8");
      resolve({
        status: code ?? 1,
        files: stdout.split("\0").filter(Boolean),
        stderr,
      });
    });
    child.stdin.end(input);
  });
}

function discoverWebTestFiles(): string[] {
  const out: string[] = [];
  const walk = (dir: string, relPrefix: string) => {
    for (const entry of readdirSync(dir, { withFileTypes: true })) {
      if (entry.isDirectory()) {
        if (entry.name === "node_modules" || entry.name.startsWith(".")) {
          continue;
        }
        walk(join(dir, entry.name), `${relPrefix}/${entry.name}`);
      } else if (entry.isFile()) {
        const rel = `${relPrefix}/${entry.name}`;
        if (TEST_FILE_RE.test(rel)) {
          out.push(rel);
        }
      }
    }
  };
  walk(webRoot, ".");
  return out.sort();
}

test("test-durations.json is a valid positive-duration manifest", () => {
  const parsed = JSON.parse(readFileSync(timingsPath, "utf-8")) as Record<
    string,
    number
  >;
  const entries = Object.entries(parsed);
  expect(entries.length).toBeGreaterThan(500);
  for (const [file, seconds] of entries) {
    expect(file.startsWith("./")).toBe(false);
    expect(typeof seconds).toBe("number");
    expect(seconds).toBeGreaterThan(0);
    expect(seconds).toBeLessThan(86400);
  }
});

test("KK/LPT sharder forms an exact disjoint complete cover over all real web tests", async () => {
  const allFiles = discoverWebTestFiles();
  expect(allFiles.length).toBeGreaterThan(500);

  for (const count of [2, 4, 8]) {
    const seen = new Set<string>();
    const allAssigned: string[] = [];
    for (let i = 1; i <= count; i++) {
      const res = await runSharder(allFiles, `${i}/${count}`);
      expect(res.status).toBe(0);
      expect(res.files.length).toBeGreaterThan(0);
      for (const f of res.files) {
        expect(seen.has(f)).toBe(false);
        seen.add(f);
        allAssigned.push(f);
      }
    }
    expect(allAssigned.sort()).toEqual([...allFiles].sort());
  }
});

test("KK/LPT sharder dramatically reduces makespan and spread on real web/ durations (m=4)", async () => {
  const timings = JSON.parse(readFileSync(timingsPath, "utf-8")) as Record<
    string,
    number
  >;
  const files = Object.keys(timings)
    .sort()
    .map((f) => `./${f}`);
  const shardLoads: number[] = [];
  for (let i = 1; i <= 4; i++) {
    const res = await runSharder(files, `${i}/4`);
    expect(res.status).toBe(0);
    const load = res.files.reduce(
      (acc, f) => acc + (timings[f.replace(/^\.\//, "")] ?? 0),
      0,
    );
    shardLoads.push(load);
  }
  const makespan = Math.max(...shardLoads);
  const minLoad = Math.min(...shardLoads);
  const mean = shardLoads.reduce((a, b) => a + b, 0) / shardLoads.length;
  expect(makespan / mean).toBeLessThan(1.01);
  expect(makespan - minLoad).toBeLessThan(0.5);
});

test("adding an unmeasured test file does not reshuffle measured shards", async () => {
  const allFiles = discoverWebTestFiles();
  const baseByShard = await Promise.all(
    [1, 2, 3, 4].map(async (i) => new Set((await runSharder(allFiles, `${i}/4`)).files)),
  );
  const withNew = [
    ...allFiles,
    "./tests/__synthetic_brand_new_unmeasured__.test.ts",
  ];
  let newFileFound = 0;
  for (let i = 1; i <= 4; i++) {
    const next = new Set((await runSharder(withNew, `${i}/4`)).files);
    for (const f of baseByShard[i - 1]) {
      expect(next.has(f)).toBe(true);
    }
    if (next.has("./tests/__synthetic_brand_new_unmeasured__.test.ts")) {
      newFileFound += 1;
    }
  }
  expect(newFileFound).toBe(1);
});

test("rejects malformed shard selectors and handles empty shards cleanly", async () => {
  const sample = ["./tests/a.test.ts", "./tests/b.test.ts"];
  for (const bad of ["0/4", "5/4", "1/0", "abc", "1"]) {
    expect((await runSharder(sample, bad, null)).status).toBe(2);
  }
  const seen = new Set<string>();
  for (let i = 1; i <= 4; i++) {
    const res = await runSharder(sample, `${i}/4`, null);
    expect(res.status).toBe(0);
    for (const f of res.files) {
      seen.add(f);
    }
  }
  expect([...seen].sort()).toEqual(sample);
});
