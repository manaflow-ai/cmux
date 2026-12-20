import { describe, expect, test } from "bun:test";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { checkBrowserLaneSource } from "../scripts/check-browser-test-lanes";
import {
  findDesignTokenViolations,
  findDesignTokenViolationsAsync,
  inlineStyleFindings,
  scriptMotionFindings,
  tsTokenCopies,
} from "../scripts/check-design-tokens";
import { findFixedWaits } from "../scripts/check-fixed-waits";
import { checkFrameReadsSource } from "../scripts/check-frame-reads";
import { normalizeSelector, rawSelectors, type OwnedSelector } from "../scripts/check-pane-selectors";
import {
  findHandSetRoles,
  findMultiSpace,
  findNarration,
  findRedundantOpenButtons,
  findRepeatedLeadingLabels,
  scanTree,
  scanTreeAsync,
} from "../scripts/check-ui-review";
import {
  inferOxcLang,
  jsxTextGetText,
  jsxTextStart,
  lineIndexAt,
  lineNumberAt,
  parseOxc,
  resolveOxcCheckWorkers,
  runOxcWorkers,
  walkOxcStack,
  type OxcNode,
} from "../scripts/oxcAst";

describe("oxcAst helpers", () => {
  test("inferOxcLang maps extensions cleanly", () => {
    expect(inferOxcLang("a.tsx")).toBe("tsx");
    expect(inferOxcLang("a.jsx")).toBe("jsx");
    expect(inferOxcLang("a.mjs")).toBe("js");
    expect(inferOxcLang("a.cjs")).toBe("js");
    expect(inferOxcLang("a.ts")).toBe("ts");
    expect(inferOxcLang("a.mts")).toBe("ts");
  });

  test("lineIndexAt / lineNumberAt handle LF, CRLF, CR, and UTF-16 surrogate pairs", () => {
    const src = "// café 🚀\r\nconst a = 1;\rconst b = 2;\nconst c = 3;";
    const parsed = parseOxc("a.ts", src, "ts");
    expect(lineIndexAt(parsed, 0)).toBe(0);
    expect(lineNumberAt(parsed, src.indexOf("const a"))).toBe(2);
    expect(lineNumberAt(parsed, src.indexOf("const b"))).toBe(3);
    expect(lineNumberAt(parsed, src.indexOf("const c"))).toBe(4);
  });

  test("jsxTextStart and jsxTextGetText skip leading whitespace matching ts.JsxText.getStart/getText", () => {
    const src = "const el = <div>\n  Hello   world\n</div>;";
    const parsed = parseOxc("a.tsx", src, "tsx");
    let found: OxcNode | undefined;
    walkOxcStack(parsed.program as unknown as OxcNode, (node) => {
      if (node.type === "JSXText") found = node;
    });
    expect(found).toBeDefined();
    expect(lineNumberAt(parsed, jsxTextStart(found!, src))).toBe(2);
    expect(jsxTextGetText(found!, src)).toBe("Hello   world\n");
  });

  test("resolveOxcCheckWorkers honors explicit override, CPU budget, and default cap", () => {
    expect(resolveOxcCheckWorkers({ CMUX_AST_CHECK_WORKERS: "1" }, 32)).toBe(1);
    expect(resolveOxcCheckWorkers({ CMUX_AST_CHECK_WORKERS: "4" }, 32)).toBe(4);
    expect(resolveOxcCheckWorkers({ CMUX_CI_CPU_BUDGET: "3" }, 32)).toBe(3);
    expect(resolveOxcCheckWorkers({ CMUX_CI_CPU_BUDGET: "16" }, 32)).toBe(6);
    expect(resolveOxcCheckWorkers({}, 32)).toBe(6);
    expect(resolveOxcCheckWorkers({}, 2)).toBe(2);
    expect(resolveOxcCheckWorkers({ CMUX_AST_CHECK_WORKERS: "invalid", CMUX_CI_CPU_BUDGET: "0" }, 4)).toBe(4);
  });

  test("runOxcWorkers falls back inline below minItems and when maxWorkers === 1", async () => {
    const seen: number[] = [];
    const result = await runOxcWorkers({
      scriptUrl: import.meta.url,
      tag: "inline-test",
      items: ["a", "b", "c"],
      minItems: 10,
      runInline: (batch) => {
        for (const entry of batch) seen.push(entry.index);
        return batch.map((entry) => entry.item.toUpperCase());
      },
      merge: (parts) => parts.flat(),
    });
    expect(result).toEqual(["A", "B", "C"]);
    expect(seen).toEqual([0, 1, 2]);
  });
});

describe("oxc-parser AST check edge-case parity", () => {
  test("check-design-tokens handles optional chaining, parens, non-plain numbers, and multiline JSXText", () => {
    // Optional chaining in expect subject
    const copies = tsTokenCopies("../test/a.test.ts", 'expect(el?.style?.gap).toBe("2px");');
    expect(copies).toHaveLength(1);
    expect(copies[0]!.token).toBe("--grid-half-step");

    // Parenthesized / asserted inline style values
    const inline = inlineStyleFindings("a.tsx", `const el = <div style={{ padding: (5 as number) }} />;`);
    expect(inline.map((f) => [f.kind, f.property, f.value])).toEqual([["spacing", "padding", "5px"]]);

    // Parenthesized numeric literal in variable declaration does NOT trigger bindingName (matches TS AST)
    expect(scriptMotionFindings("a.ts", "const durationMs = (180);")).toHaveLength(0);

    // Non-plain numeric literals matching vs not matching SCALE.ms (80, 120, 180, 240)
    expect(scriptMotionFindings("a.ts", "const durationMs = 0xb4;")).toHaveLength(1);
    expect(scriptMotionFindings("a.ts", "const durationMs = 1_80;")).toHaveLength(1);
    expect(scriptMotionFindings("a.ts", "const durationMs = 1.8e2;")).toHaveLength(1);
    expect(scriptMotionFindings("a.ts", "const durationMs = .18e3;")).toHaveLength(1);
    expect(scriptMotionFindings("a.ts", "const durationMs = 1_000; const mask = 0xff;")).toHaveLength(0);

    // Multiline JSXText reports the line where non-whitespace text begins (line 2, not line 1)
    const motionStep = `${180}ms`;
    const jsxMotion = scriptMotionFindings("a.tsx", `const el = <span>\n  ${motionStep}\n</span>;`);
    expect(jsxMotion.map((f) => [f.line, f.value])).toEqual([[2, motionStep]]);

    // Adversarial long digit runs complete without ReDoS backtracking
    const t0 = performance.now();
    expect(scriptMotionFindings("a.ts", `const durationMs = ${"1".repeat(50_000)};`)).toHaveLength(0);
    expect(performance.now() - t0).toBeLessThan(200);
  });

  test("check-ui-review handles multiline JSXText, optional chaining, and enclosingName shapes", () => {
    // Multiline JSXText reports line 2 (matching ts.JsxText.getStart())
    const multi = findMultiSpace("src/pages/Demo.tsx", "const el = <span>\n  Two  spaces\n</span>;");
    expect(multi.map((f) => f.line)).toEqual([2]);

    // Optional chaining in t?.("k") and items?.map(...)
    const translations = new Map([["k", "This task works in parallel"]]);
    expect(findNarration("src/pages/Demo.tsx", 'const el = <span>{t?.("k")}</span>;', translations)).toHaveLength(1);
    expect(
      findRepeatedLeadingLabels("src/pages/Demo.tsx", "items?.map((x) => <span>Agent {x.name}</span>);"),
    ).toHaveLength(1);

    // enclosingName resolves class, method, variable, and skips `role:` property itself
    const roles = findHandSetRoles(
      "src/pages/Demo.tsx",
      [
        "class Widget {",
        '  render() { return <div role="menu" />; }',
        "}",
        'const bag = { panel: { role: "listbox" } };',
      ].join("\n"),
    );
    expect(roles.map((f) => f.fingerprint)).toEqual(["menu|div|render", "listbox|props|panel"]);

    // Redundant Open button inside clickable row
    const redundant = findRedundantOpenButtons(
      "src/pages/Demo.tsx",
      "const el = <div onClick={open}><button>Open</button></div>;",
    );
    expect(redundant).toHaveLength(1);
  });

  test("check-pane-selectors sound prefilter preserves escaped quotes, combinators, and escapes", () => {
    const owned = new Map<string, OwnedSelector>([
      [
        normalizeSelector('aside.cmux-synth-panel[data-presence="shown"]'),
        { name: "SESSION_INFO_SHOWN", module: "/m/s.ts", value: 'aside.cmux-synth-panel[data-presence="shown"]' },
      ],
      [
        normalizeSelector(".cmux-synth-main > .cmux-synth-dock"),
        { name: "MAIN_DOCK", module: "/m/s.ts", value: ".cmux-synth-main > .cmux-synth-dock" },
      ],
    ]);
    // Double-quoted JS string with escaped inner quotes
    expect(
      rawSelectors("t.ts", 'page.locator("aside.cmux-synth-panel[data-presence=\\"shown\\"]");', owned),
    ).toHaveLength(1);
    // Unquoted attribute value and tight combinator spacing
    expect(rawSelectors("t.ts", 'page.locator("aside.cmux-synth-panel[data-presence=shown]");', owned)).toHaveLength(1);
    expect(rawSelectors("t.ts", 'page.locator(".cmux-synth-main>.cmux-synth-dock");', owned)).toHaveLength(1);
    // Template literal with extra whitespace across lines
    expect(rawSelectors("t.ts", "page.locator(`.cmux-synth-main\n  >  .cmux-synth-dock`);", owned)).toHaveLength(1);
    // Character escape still falls through to Oxc AST
    expect(
      rawSelectors("t.ts", String.raw`page.locator(".cmux-synth-main > .cmux-synth-do\u0063k");`, owned),
    ).toHaveLength(1);
    // Non-matching partial tokens skip cleanly
    expect(rawSelectors("t.ts", 'const x = "cmux-synth-main"; const y = "cmux-synth-dock";', owned)).toHaveLength(0);
  });

  test("check-fixed-waits handles shorthand properties once and ignores method declarations as named helpers", () => {
    const shorthand = [
      "async function settle() { await new Promise((r) => setTimeout(r, 50)); }",
      "export function make() { return { settle }; }",
    ].join("\n");
    // Line 1 (setTimeout inside settle) + Line 2 (single shorthand reference `{ settle }`, NOT double-counted)
    expect(findFixedWaits("test/a.test.ts", shorthand)).toEqual(["test/a.test.ts:1", "test/a.test.ts:2"]);

    // Class method containing fixed wait does NOT register the method name as a free helper
    const methodCase = [
      "class Helper {",
      "  async wait() { await new Promise((r) => setTimeout(r, 50)); }",
      "}",
      "const wait = () => {};",
      "wait();",
    ].join("\n");
    expect(findFixedWaits("test/a.test.ts", methodCase)).toEqual(["test/a.test.ts:2"]);
  });

  test("check-browser-test-lanes and check-frame-reads handle export type, require, optional chaining, and shared AST", () => {
    const root = path.resolve(import.meta.dir, "..");
    const testFile = path.join(root, "test/sample-browser.test.ts");
    const validWithExportType = [
      'import { chromium } from "playwright";',
      'import { requireBrowserLane } from "./support/requireBrowserLane";',
      "export type Row = { id: string };",
      'await requireBrowserLane("sample", async () => { void chromium; });',
    ].join("\n");
    expect(checkBrowserLaneSource(testFile, validWithExportType)).toEqual([]);

    const withTsImportEquals = 'import pw = require("playwright"); void pw;';
    expect(checkBrowserLaneSource(testFile, withTsImportEquals)).toHaveLength(1);

    const optChainRaf = [
      'import { chromium } from "playwright";',
      "window?.requestAnimationFrame(() => { void el.scrollTop; });",
      "window?.requestAnimationFrame(() => { el.scrollTop = 0; });",
    ].join("\n");
    let shared: ReturnType<typeof parseOxc> | undefined;
    checkBrowserLaneSource(testFile, optChainRaf, (ast) => {
      shared = ast;
    });
    expect(shared).toBeDefined();
    expect(checkFrameReadsSource(testFile, optChainRaf, shared)).toHaveLength(1);
  });

  test("async worker scans match synchronous scans with exact finding-for-finding parity", async () => {
    const syncTokens = findDesignTokenViolations();
    const asyncTokens = await findDesignTokenViolationsAsync();
    expect(asyncTokens).toEqual(syncTokens);

    const syncUi = scanTree();
    const asyncUi = await scanTreeAsync();
    expect(asyncUi).toEqual(syncUi);
  }, 30_000);
});

describe("adversarial review regressions (Findings 1-7)", () => {
  test("Finding 1: check-fixed-waits ignores ObjectPattern and TSParameterProperty declarations", () => {
    const src = [
      "async function settle() { await new Promise((r) => setTimeout(r, 50)); }",
      "const { settle: alias } = make();",
      "const { settle } = make();",
      "function foo({ settle }: { settle: () => void }) { void alias; }",
      "class C { constructor(public settle: () => void) {} }",
    ].join("\n");
    // Only line 1 (setTimeout inside settle) should count; none of the destructuring/parameter declarations count.
    expect(findFixedWaits("test/a.test.ts", src)).toEqual(["test/a.test.ts:1"]);
  });

  test("Finding 2: check-frame-reads handles typed Promise executor parameter annotations", () => {
    const root = path.resolve(import.meta.dir, "..");
    const testFile = path.join(root, "test/typed-raf.test.ts");
    const src = [
      'import { chromium } from "playwright";',
      "void chromium;",
      "const frame = () => new Promise<void>((resolve: () => void) => requestAnimationFrame(resolve));",
    ].join("\n");
    const errors = checkFrameReadsSource(testFile, src);
    expect(errors).toHaveLength(1);
    expect(errors[0]).toContain("awaits a frame in frame()");
  });

  test("Finding 3: check-browser-test-lanes catches empty re-exports and allows export default interface", () => {
    const root = path.resolve(import.meta.dir, "..");
    const testFile = path.join(root, "test/reexport-browser.test.ts");
    expect(checkBrowserLaneSource(testFile, 'export {} from "playwright";')).toHaveLength(1);
    expect(checkBrowserLaneSource(testFile, 'export type {} from "playwright";')).toHaveLength(1);

    const validDefaultInterface = [
      'import { chromium } from "playwright";',
      'import { requireBrowserLane } from "./support/requireBrowserLane";',
      "export default interface Row { id: string }",
      'await requireBrowserLane("sample", async () => { void chromium; });',
    ].join("\n");
    expect(checkBrowserLaneSource(testFile, validDefaultInterface)).toEqual([]);
  });

  test("Finding 4: runOxcWorkers rejects when a worker exits with code 0 without posting a result", async () => {
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "cmux-oxc-worker-exit-"));
    const silentWorker = path.join(tmpDir, "silent-worker.mjs");
    fs.writeFileSync(silentWorker, "process.exit(0);\n", "utf8");
    try {
      await expect(
        runOxcWorkers({
          scriptUrl: `file://${silentWorker}`,
          tag: "silent-exit-test",
          items: ["a", "b"],
          minItems: 1,
          itemsPerWorker: 1,
          maxWorkers: 2,
          runInline: () => [],
          merge: (parts) => parts.flat(),
        }),
      ).rejects.toThrow(/without posting a result/);
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });

  test('Finding 5: check-frame-reads ignores non-browser tests mentioning from "playwright" in comments or strings', () => {
    const root = path.resolve(import.meta.dir, "..");
    const testFile = path.join(root, "test/non-browser-fixture.test.ts");
    const commentFixture = [
      '// Example fixture: import { chromium } from "playwright";',
      'const sample = `import { chromium } from "playwright";`;',
      "const frame = () => new Promise((resolve) => requestAnimationFrame(resolve));",
      "void sample; void frame;",
    ].join("\n");
    expect(checkFrameReadsSource(testFile, commentFixture)).toEqual([]);
  });

  test("Finding 6: check-pane-selectors sound prefilter preserves escaped JS whitespace (\\t, \\n, \\r)", () => {
    const owned = new Map<string, OwnedSelector>([
      [
        normalizeSelector(".cmux-synth-main > .cmux-synth-dock"),
        { name: "MAIN_DOCK", module: "/m/s.ts", value: ".cmux-synth-main > .cmux-synth-dock" },
      ],
      [
        normalizeSelector(".cmux-synth-box .cmux-synth-field"),
        { name: "BOX_FIELD", module: "/m/s.ts", value: ".cmux-synth-box .cmux-synth-field" },
      ],
    ]);
    expect(
      rawSelectors("t.ts", String.raw`page.locator(".cmux-synth-main\t>\n.cmux-synth-dock");`, owned),
    ).toHaveLength(1);
    expect(rawSelectors("t.ts", String.raw`page.locator(".cmux-synth-box\r\n.cmux-synth-field");`, owned)).toHaveLength(
      1,
    );
  });

  test("Finding 7: check-design-tokens bindingName handles TSParameterProperty and PrivateIdentifier", () => {
    const src = [
      "class Anim {",
      "  #durationMs = 180;",
      "  constructor(public foldMs = 180) {",
      "    this.#durationMs = 180;",
      "    expect(this.#durationMs).toBe(180);",
      "  }",
      "}",
    ].join("\n");
    expect(scriptMotionFindings("a.ts", src).map((f) => [f.line, f.value])).toEqual([
      [2, "180"],
      [3, "180"],
      [4, "180"],
      [5, "180"],
    ]);
  });
});
