import { expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { copyFileSync, mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { removeDir, tempDir } from "./tmp.ts";

// Run the real script against a dependency-free project. The first Bun process fails the
// required test. Only the second process, running the file by itself, sees the marker.
const fail = 'test("required", () => { writeFileSync("once", ""); expect(1).toBe(2); });';
const pass = 'test("required", () => expect(1).toBe(1));';
function retry(body: string, first = fail) {
  const cwd = tempDir("retry");
  try {
    mkdirSync(join(cwd, "scripts"));
    mkdirSync(join(cwd, "test"));
    copyFileSync(join(import.meta.dir, "../scripts/run-tests.sh"), join(cwd, "scripts/run-tests.sh"));
    writeFileSync(join(cwd, "package.json"), '{"name":"fixture","version":"1.0.0"}');
    writeFileSync(join(cwd, "test/not-required.txt"), "# no exceptions\n");
    writeFileSync(join(cwd, "test/example.test.ts"), `
      import { afterAll, expect, test } from "bun:test";
      import { existsSync, writeFileSync } from "node:fs";
      if (!existsSync("once")) {
        ${first}
      } else {
        ${body}
      }
    `);
    const run = spawnSync("bash", ["scripts/run-tests.sh", "test/example.test.ts"], {
      cwd,
      encoding: "utf8",
      env: { ...process.env, CI_TOOLS: cwd, FORCE_COLOR: "0", NO_COLOR: "1" },
    });
    expect(run.stdout).toContain("== again: test/example.test.ts");
    return { status: run.status, output: run.stdout.split("== again: test/example.test.ts")[1]! };
  } finally {
    removeDir(cwd);
  }
}

for (const [reason, body] of [
  ["early exit", "process.exit(0);"],
  ["zero tests", ""],
  ["missing final report", pass + " afterAll(() => process.exit(0));"],
  ["only a different test passed", 'test.skip("required", () => {}); test("required extra", () => {});'],
  ["pass printed by another test", 'test("other", () => console.log("(pass) required"));'],
  ["another test failed", 'test("other", () => expect(1).toBe(2));'],
] as const) {
  test(`a retry without a confirmed pass stays red (${reason})`, () => {
    const { status, output } = retry(body);
    expect(status).toBe(1);
    expect(output).toContain("red: cloud-ts: test/example.test.ts: required");
    expect(output).not.toContain("unsteady:");
  });
}

test("a counted retry clears only the test that passed", () => {
  for (const other of ["", 'test("other", () => expect(1).toBe(2));']) {
    const { status, output } = retry(pass + other);
    expect(status).toBe(other ? 1 : 0);
    expect(output).toContain("unsteady: test/example.test.ts: required");
    expect(output).not.toContain("red: cloud-ts: test/example.test.ts: required");
    if (other) expect(output).toContain("red: cloud-ts: test/example.test.ts: other");
  }
});

test("a successful retry cannot clear a second failure it omitted", () => {
  const { status, output } = retry(pass, fail + 'test("second", () => expect(1).toBe(2));');
  expect(status).toBe(1);
  expect(output).toContain("unsteady: test/example.test.ts: required");
  expect(output).toContain("red: cloud-ts: test/example.test.ts: second");
});

test("an error outside a test needs a clean retry that ran tests", () => {
  const outside = 'writeFileSync("once", ""); throw new Error("outside");';
  expect(retry("", outside).status).toBe(1);
  const { status, output } = retry(pass, outside);
  expect(status).toBe(0);
  expect(output).toContain("unsteady: test/example.test.ts: an error outside a test");
});
