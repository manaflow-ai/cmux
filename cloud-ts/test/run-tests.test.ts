import { expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { copyFileSync, mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { removeDir, tempDir } from "./tmp.ts";

// Run the real script against a dependency-free project. The first Bun process fails the
// required test. Only the second process, running the file by itself, sees the marker.
const fail = 'test("required", () => { writeFileSync("once", ""); expect(1).toBe(2); });';
const pass = 'test("required", () => expect(1).toBe(1));';
function runFixture(body: string, first = fail, exceptions = "# no exceptions\n") {
  const cwd = tempDir("retry");
  try {
    mkdirSync(join(cwd, "scripts"));
    mkdirSync(join(cwd, "test"));
    copyFileSync(join(import.meta.dir, "../scripts/run-tests.sh"), join(cwd, "scripts/run-tests.sh"));
    writeFileSync(join(cwd, "package.json"), '{"name":"fixture","version":"1.0.0"}');
    writeFileSync(join(cwd, "test/not-required.txt"), exceptions);
    writeFileSync(join(cwd, "test/example.test.ts"), `
      import { afterAll, describe, expect, test } from "bun:test";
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
    return { status: run.status, output: run.stdout };
  } finally {
    removeDir(cwd);
  }
}

function retry(body: string, first = fail) {
  const { status, output } = runFixture(body, first);
  const marker = "== again: test/example.test.ts";
  expect(output).toContain(marker);
  return { status, output: output.split(marker)[1]! };
}

for (const [reason, body] of [
  ["early exit", "process.exit(0);"],
  ["zero tests", ""],
  ["missing final report", pass + " afterAll(() => process.exit(0));"],
  ["only a different test passed", 'test.skip("required", () => {}); test("required extra", () => {});'],
  ["pass printed by another test", 'test("other", () => console.log("(pass) required"));'],
  ["pass logged to stderr", 'test("other", () => console.error("(pass) required"));'],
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

test("a passing sibling cannot clear a missing or skipped test with the same name", () => {
  const skipped = 'test.skip("required", () => {});';
  for (const [first, second] of [[pass + fail, pass], [pass + fail, pass + skipped], [fail, pass + skipped]] as const) {
    const { status, output } = retry(second, first);
    expect(status).toBe(1);
    expect(output).toContain("red: cloud-ts: test/example.test.ts: required");
    expect(output).not.toContain("unsteady:");
  }
});

test("a skip cannot resolve an error between tests", () => {
  const { status, output } = retry('test.skip("other", () => {});', 'writeFileSync("once", ""); throw Error("outside");');
  expect(status).toBe(1);
  expect(output).toContain("red: cloud-ts: test/example.test.ts: an error outside a test");
});

test("a whole-suite retry must account for failures seen before a missing count", () => {
  const partial = fail + " afterAll(() => process.exit(0));";
  const missed = runFixture('test("other", () => {});', partial);
  expect(missed.output).toContain("== no count of 1 files");
  expect(missed.status).toBe(1);
  expect(missed.output).toContain("red: cloud-ts: test/example.test.ts: required");
  const recovered = runFixture(pass, partial);
  expect(recovered.status).toBe(0);
  expect(recovered.output).toContain("unsteady: test/example.test.ts: required");
});

test("an initial pass and a listed failure need no retry", () => {
  const clean = runFixture("", pass);
  expect(clean.status).toBe(0);
  expect(clean.output).not.toContain("== again:");
  const listed = runFixture("", fail, "test/example.test.ts: required\n");
  expect(listed.status).toBe(0);
  expect(listed.output).toContain("not required: test/example.test.ts: required");
  expect(listed.output).not.toContain("== again:");
});

test("a retry matches the full nested test name in the report", () => {
  const scoped = (name: string, body: string) => `describe("a & b", () => describe("${name}", () => { ${body} }));`;
  const first = scoped("inner", fail);
  expect(retry(scoped("other", pass), first).status).toBe(1);
  const recovered = retry(scoped("inner", pass), first);
  expect(recovered.status).toBe(0);
  expect(recovered.output).toContain("unsteady: test/example.test.ts: a & b > inner > required");
});
