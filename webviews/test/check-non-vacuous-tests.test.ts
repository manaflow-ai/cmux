import { describe, expect, test } from "bun:test";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  collectMutantCandidates,
  findingSignature,
  lintTestSource,
  loadBaseline,
  maskCommentsAndStrings,
  runMutationProbe,
  scanFiles,
  writeBaseline,
} from "../scripts/check-non-vacuous-tests";

describe("maskCommentsAndStrings", () => {
  test("preserves line count and blanks comments, strings, templates, and regexes", () => {
    const src = [
      "// expect(true).toBe(true)",
      "/* if (x) { expect(1).toBe(1); } */",
      'const a = "expect(1).toBe(1)";',
      "const b = `prefix ${expect(real).toBe(2)} suffix`;",
      "const re = /test\\(\\)\\/expect/g;",
    ].join("\n");

    const masked = maskCommentsAndStrings(src);
    expect(masked.length).toBe(src.length);
    expect(masked.split("\n").length).toBe(src.split("\n").length);
    expect(masked).not.toContain("true");
    expect(masked).toContain("expect(real).toBe(2)");
  });
});

describe("Rule 1: zero-assertions", () => {
  test("catches tests with zero assertions and ignores non-test .test() calls", () => {
    const src = `
      const re = /abc/;
      re.test("abc");

      test("empty test", () => {});

      it("setup only without assertion", () => {
        const value = 1 + 2;
        void value;
      });
    `;
    const res = lintTestSource(src, "sample.test.ts");
    expect(res.testsScanned).toBe(2);
    expect(res.findings.map((f) => [f.rule, f.testName])).toEqual([
      ["zero-assertions", "empty test"],
      ["zero-assertions", "setup only without assertion"],
    ]);
  });

  test("allows expect<T>, assert, FSM checks, local helpers, throws, describe.skip, and inline allow", () => {
    const src = `
      const near = (a: number, b: number) => expect(a).toBe(b);
      function verifyPair(x: number) {
        near(x, 1);
      }

      describe.skip("runtime skipped", () => test("chromium", () => {}));

      test("generic expect", () => {
        expect<unknown>(1).toBe(1 + 0);
      });

      test("uses local expression helper", () => {
        near(2, 2);
      });

      test("uses transitive local helper", () => {
        verifyPair(1);
      });

      test("uses assertFSM", () => {
        assertFSM(spec);
      });

      test("explicit throw", () => {
        if (!ready) throw new Error("not ready");
      });

      // non-vacuous-ok: deliberate smoke check
      test("explicitly allowed", () => {
        boot();
      });
    `;
    const res = lintTestSource(src, "ok.test.ts");
    expect(res.findings).toEqual([]);
  });
});

describe("Rule 2: tautological-assertion", () => {
  test("catches literal and self-identical assertions across expect and assert", () => {
    const src = `
      test("tautologies", () => {
        expect(true).toBe(true);
        expect(false).toBe(false);
        expect(42).toBe(42);
        expect("same").toBe("same");
        expect(result.value).toEqual(result.value);
        expect(true).toBeTruthy();
        expect(false).toBeFalsy();
        expect(null).toBeNull();
        expect(undefined).toBeUndefined();
        assert(true);
        assert.ok(true);
        assert.strictEqual(x, x);
      });
    `;
    const res = lintTestSource(src, "taut.test.ts");
    expect(res.findings.every((f) => f.rule === "tautological-assertion")).toBe(true);
    expect(res.findings.length).toBe(12);
  });

  test("does not flag negated, side-effecting call, NaN, or non-identical assertions", () => {
    const src = `
      test("valid assertions", () => {
        expect(a).toBe(b);
        expect(a).not.toBe(a);
        expect(nextId()).toBe(nextId());
        expect(NaN).toBe(NaN);
      });
    `;
    const res = lintTestSource(src, "valid.test.ts");
    expect(res.findings).toEqual([]);
  });
});

describe("Rule 3: conditional-only-assertions", () => {
  test("catches tests whose only assertions live inside if/while/switch/short-circuit guards", () => {
    const src = `
      test("if-only guard", () => {
        const item = findItem();
        if (item) {
          expect(item.ok).toBe(true);
        }
      });

      test("while-only guard", () => {
        while (pending() > 0) {
          expect(step()).toBeLessThan(10);
        }
      });

      test("short-circuit guard", () => {
        ready && expect(count).toBeGreaterThan(0);
      });
    `;
    const res = lintTestSource(src, "cond.test.ts");
    expect(res.findings.map((f) => [f.rule, f.testName])).toEqual([
      ["conditional-only-assertions", "if-only guard"],
      ["conditional-only-assertions", "while-only guard"],
      ["conditional-only-assertions", "short-circuit guard"],
    ]);
  });

  test("allows unconditional assertions, exhaustive if/else, expect.assertions, and table-driven for loops", () => {
    const src = `
      test("exhaustive if/else", () => {
        if (mode === "a") {
          expect(run(mode)).toBe(1);
        } else {
          expect(run(mode)).toBe(2);
        }
      });

      test("expect.assertions guard", () => {
        expect.assertions(1);
        if (ready) expect(value).toBe(true);
      });

      test("unconditional plus conditional", () => {
        expect(items.length).toBeGreaterThan(0);
        if (items[0]) expect(items[0].id).toBe("a");
      });

      test("table-driven for loop", () => {
        for (const item of cases) {
          expect(parse(item.in)).toBe(item.out);
        }
      });
    `;
    const res = lintTestSource(src, "cond-ok.test.ts");
    expect(res.findings).toEqual([]);
  });
});

describe("Rule 4: swallowed-exception-assertion", () => {
  test("catches try { expect(...) } catch {} that silently swallows AssertionError", () => {
    const src = `
      test("swallowed empty catch", () => {
        try {
          expect(compute()).toBe(42);
        } catch {}
      });

      test("swallowed logging catch", () => {
        try {
          expect(compute()).toBe(42);
        } catch (err) {
          console.log(err);
        }
      });
    `;
    const res = lintTestSource(src, "swallow.test.ts");
    expect(res.findings.map((f) => [f.rule, f.testName])).toEqual([
      ["swallowed-exception-assertion", "swallowed empty catch"],
      ["swallowed-exception-assertion", "swallowed logging catch"],
    ]);
  });

  test("allows catch that rethrows, calls expect.unreachable, or asserts on the error", () => {
    const src = `
      test("rethrows", () => {
        try {
          expect(compute()).toBe(42);
        } catch (err) {
          cleanup();
          throw err;
        }
      });

      test("unreachable catch", () => {
        try {
          expect(compute()).toBe(42);
        } catch {
          expect.unreachable("should not throw");
        }
      });

      test("asserts error in catch", () => {
        try {
          runRisky();
          expect(false).toBe(true);
        } catch (err) {
          expect(String(err)).toContain("boom");
        }
      });
    `;
    const res = lintTestSource(src, "swallow-ok.test.ts");
    expect(res.findings).toEqual([]);
  });
});

describe("Baseline ratcheting and fast --mutate probe", () => {
  test("baseline suppresses known debt and flags any new vacuous test", () => {
    const dir = mkdtempSync(join(tmpdir(), "cmux-non-vacuous-baseline-"));
    try {
      const f1 = join(dir, "legacy.test.ts");
      const f2 = join(dir, "new.test.ts");
      const baselineFile = join(dir, "baseline.tsv");

      writeFileSync(f1, `test("legacy empty", () => {});\n`, "utf8");
      const first = scanFiles([f1], dir);
      expect(first.findings.length).toBe(1);

      writeBaseline(baselineFile, first.findings);
      const baseline = loadBaseline(baselineFile);

      writeFileSync(f2, `test("new tautology", () => { expect(1).toBe(1); });\n`, "utf8");
      const second = scanFiles([f1, f2], dir);
      const active = second.findings.filter((f) => !baseline.has(findingSignature(f)));
      expect(active.length).toBe(1);
      expect(active[0]!.rule).toBe("tautological-assertion");
      expect(active[0]!.testName).toBe("new tautology");
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test("mutation probe kills 100% of mutants on strong tests, flags survivors on weak tests, and restores source", () => {
    const dir = mkdtempSync(join(tmpdir(), "cmux-non-vacuous-mutate-"));
    try {
      const srcPath = join(dir, "gate.ts");
      const strongTestPath = join(dir, "gate-strong.test.ts");
      const weakTestPath = join(dir, "gate-weak.test.ts");

      const originalSource = [
        "export function canRetry(attempt: number, online: boolean, paused: boolean): boolean {",
        "  if (!online || paused) return false;",
        "  if (attempt >= 3) return false;",
        "  return true;",
        "}",
        "",
      ].join("\n");

      writeFileSync(srcPath, originalSource, "utf8");
      writeFileSync(
        strongTestPath,
        [
          'import { expect, test } from "bun:test";',
          'import { canRetry } from "./gate";',
          'test("covers all boundaries", () => {',
          "  expect(canRetry(0, true, false)).toBe(true);",
          "  expect(canRetry(2, true, false)).toBe(true);",
          "  expect(canRetry(3, true, false)).toBe(false);",
          "  expect(canRetry(0, false, false)).toBe(false);",
          "  expect(canRetry(0, true, true)).toBe(false);",
          "});",
          "",
        ].join("\n"),
        "utf8",
      );
      writeFileSync(
        weakTestPath,
        [
          'import { expect, test } from "bun:test";',
          'import { canRetry } from "./gate";',
          'test("weak test misses boundary and paused flag", () => {',
          "  expect(canRetry(0, true, false)).toBe(true);",
          "});",
          "",
        ].join("\n"),
        "utf8",
      );

      const candidates = collectMutantCandidates(originalSource);
      expect(candidates.length).toBeGreaterThanOrEqual(4);

      const strong = runMutationProbe({
        sourcePath: srcPath,
        testPath: strongTestPath,
        cwd: dir,
      });
      expect(strong.baselinePassed).toBe(true);
      expect(strong.totalMutants).toBe(candidates.length);
      expect(strong.killed).toBe(candidates.length);
      expect(strong.survived).toBe(0);
      expect(strong.mutationScore).toBe(1);
      expect(strong.elapsedMs).toBeLessThan(2_000);
      expect(readFileSync(srcPath, "utf8")).toBe(originalSource);

      const weak = runMutationProbe({
        sourcePath: srcPath,
        testPath: weakTestPath,
        cwd: dir,
      });
      expect(weak.baselinePassed).toBe(true);
      expect(weak.survived).toBeGreaterThan(0);
      expect(weak.mutationScore).toBeLessThan(1);
      expect(weak.elapsedMs).toBeLessThan(2_000);
      expect(readFileSync(srcPath, "utf8")).toBe(originalSource);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });
});
