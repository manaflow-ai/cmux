import { describe, expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { duplicates } from "../scripts/check-duplicate-bindings.mjs";
import { nestedGlassInCss, nestedGlassInTsx } from "../scripts/check-no-nested-glass";
import {
  backdropRules,
  checkOneMaterial,
  hostFills,
  parseCss,
  stripCssComments,
  unmarkedSurfaces,
} from "../scripts/check-one-material";
import { edgeFindings } from "../scripts/check-one-stroke";
import { findHoverRevealViolations } from "../scripts/check-popup-hover-reveals";

const WEB_ROOT = join(import.meta.dir, "..");

describe("Wave 27 PR-gating check optimizations & soundness", () => {
  test("check-duplicate-bindings preserves UTF-16 line numbers and serial/parallel CLI parity under Node", () => {
    const src = ['const header = "😀";', 'import { paneSends } from "./m";', "export const paneSends = {};", ""].join(
      "\n",
    );
    expect(duplicates("sample.ts", src)).toEqual([
      "Identifier `paneSends` is imported (line 2) and declared again (line 3)",
    ]);

    const dir = mkdtempSync(join(tmpdir(), "wave27-dup-"));
    try {
      for (let i = 0; i < 420; i++) {
        writeFileSync(
          join(dir, `f${i}.ts`),
          i === 210 ? 'import { dup } from "./other";\nexport const dup = 1;\n' : `export const val${i} = ${i};\n`,
        );
      }
      const script = join(WEB_ROOT, "scripts/check-duplicate-bindings.mjs");
      const serial = spawnSync("node", [script, dir], {
        env: { ...process.env, CMUX_WEB_AST_WORKERS: "1" },
        encoding: "utf8",
      });
      const parallel = spawnSync("node", [script, dir], {
        env: { ...process.env, CMUX_WEB_AST_WORKERS: "3" },
        encoding: "utf8",
      });
      expect(serial.status).toBe(1);
      expect(parallel.status).toBe(1);
      expect(parallel.stdout).toBe(serial.stdout);
      expect(parallel.stderr).toBe(serial.stderr);
      expect(parallel.stderr).toContain("f210.ts: Identifier `dup` is imported (line 1) and declared again (line 2)");
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test("stripCssComments and parseCss handle quotes containing /*, comment-split tokens, and unclosed comments", () => {
    expect(stripCssComments('.a { content: "/*"; backdrop-filter: blur(8px); }')).toBe(
      '.a { content: "/*"; backdrop-filter: blur(8px); }',
    );
    expect(stripCssComments("/* don't break */ .a { back/*x*/drop-filter: blur(8px); }")).toBe(
      " .a { backdrop-filter: blur(8px); }",
    );
    expect(stripCssComments(".a { color: red; /* unclosed")).toBe(".a { color: red; ");

    // Quote containing /* must not hide a following backdrop-filter or --host-glass-fill.
    const quotedComment = '.a { content: "/*"; }\n.b { backdrop-filter: blur(12px); --host-glass-fill: #fff; }\n';
    expect(backdropRules(quotedComment, "q.css").errors.length).toBe(1);
    expect(hostFills(quotedComment, "q.css").length).toBe(1);

    // Comment-split property names must still be caught.
    const splitProp = ".a { back/*c*/drop-filter: blur(12px); --host-/*d*/glass-fill: #fff; }\n";
    expect(backdropRules(splitProp, "split.css").errors.length).toBe(1);
    expect(hostFills(splitProp, "split.css").length).toBe(1);

    // Linear-time parseCss on long declaration.
    const big = `.box { background: ${"a ".repeat(4000)}; backdrop-filter: blur(6px); }\n`;
    const t0 = performance.now();
    const rules = parseCss(big);
    expect(rules.length).toBe(1);
    expect(performance.now() - t0).toBeLessThan(200);
  });

  test("checkOneMaterial single-walk catches mock loaders, script backdrops, and unmarked surfaces in fixture root", () => {
    const dir = mkdtempSync(join(tmpdir(), "wave27-onemat-"));
    try {
      mkdirSync(join(dir, "sidebar"), { recursive: true });
      mkdirSync(join(dir, "ui"), { recursive: true });
      writeFileSync(join(dir, "sidebar/ProjectCapsDesigns.css"), ".mock { backdrop-filter: blur(10px); }\n");
      writeFileSync(join(dir, "sidebar/Live.tsx"), 'import "./ProjectCapsDesigns.css";\nexport const x = 1;\n');
      writeFileSync(join(dir, "ui/Bad.tsx"), 'export const Bad = () => <div className="ui-popup" />;\n');
      const report = checkOneMaterial(dir, { pin: 0, pending: {} });
      expect(report.errors.some((e) => e.includes("[mock] loads sidebar/ProjectCapsDesigns.css"))).toBe(true);
      expect(report.errors.some((e) => e.includes("ui/Bad.tsx:1: [surface]"))).toBe(true);

      const multiSurface = [
        'const cls = cx("ui-popup");',
        "export function S() {",
        "  return <><div className={cls} /><Popover hostGlass={false} /></>;",
        "}",
      ].join("\n");
      expect(unmarkedSurfaces(multiSurface).map((f) => f.line)).toEqual([3, 3]);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test("check-no-nested-glass preserves comment-split CSS, multi-pass local glass components, and linear JSX scan", () => {
    const css = ".ui-pop/*x*/up .child { back/*y*/drop-filter: blur(8px); }\n";
    expect(nestedGlassInCss(css, "split.css").length).toBe(1);

    const quotedCss = '.x { content: "/*"; }\n.ui-popup .inner { backdrop-filter: blur(8px); }\n';
    expect(nestedGlassInCss(quotedCss, "q.css").length).toBe(1);

    const localTsx = [
      'const Inner = () => <div className="ui-glass" />;',
      "const Wrapper = () => <Inner />;",
      "export function Demo() {",
      "  return <Popover><Wrapper /></Popover>;",
      "}",
    ].join("\n");
    expect(nestedGlassInTsx(localTsx, "Demo.tsx").length).toBe(1);

    // Ensure readTag sticky regex stays linear on files with many JSX tags / comparisons.
    const manyTags =
      "export function Big() { const ok = 1 < 2 && 3 < 4; return <Popover>" +
      "<span>x</span>".repeat(800) +
      '<div className="ui-glass" /></Popover>; }\n';
    const t0 = performance.now();
    expect(nestedGlassInTsx(manyTags, "Big.tsx").length).toBe(1);
    expect(performance.now() - t0).toBeLessThan(200);
  });

  test("check-one-stroke preserves comment-split selectors/properties and quoted /*", () => {
    expect(edgeFindings(".my-ca/*x*/rd { bor/*y*/der: 1px solid #000; }\n", "split.css").length).toBe(1);
    expect(edgeFindings('.a { content: "/*"; }\n.my-card { border: 1px solid #000; }\n', "q.css").length).toBe(1);
  });

  test("check-popup-hover-reveals preserves multiline comment line numbers and scales linearly on large CSS", () => {
    const css = [
      "/* line 1",
      "   line 2",
      "   line 3 */",
      ".row .actions { opacity: 0; }",
      ".row:hover .actions { opacity: 1; }",
    ].join("\n");
    const v = findHoverRevealViolations(css, "demo.css");
    expect(v.length).toBe(1);
    expect(v[0]!.line).toBe(4);
    expect(findHoverRevealViolations(".a { color: red; }\n", "plain.css")).toEqual([]);

    const filler = Array.from({ length: 1000 }, (_, i) => `.c${i} { color: #${i % 10}${i % 10}${i % 10}; }\n`).join("");
    const big = `${filler}.row:hover .actions { opacity: 1; }\n`;
    const t0 = performance.now();
    const bigV = findHoverRevealViolations(big, "big.css");
    expect(bigV.length).toBe(1);
    expect(bigV[0]!.line).toBe(1000);
    expect(performance.now() - t0).toBeLessThan(200);
  });
});
