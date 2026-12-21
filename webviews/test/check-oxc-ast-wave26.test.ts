import { describe, expect, test } from "bun:test";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { availableParallelism, tmpdir } from "node:os";
import { join } from "node:path";
import ts from "typescript";
import { findUnprovedLoops } from "../scripts/check-cursor-loops";
import { findAllKeyHints, findAllKeyHintsAsync, keyHintFindings } from "../scripts/check-key-hints";
import { findInSource, rules } from "../scripts/check-status-outside-dot";
import {
  findBypasses,
  findBypassesAsync,
  findCssBypasses,
  findJsxBypasses,
  parseRules,
} from "../scripts/check-surface-bypass";
import { inlineSvgs } from "../scripts/check-transcript-icons";
import {
  findUnboundedListMaps,
  scanSources as scanUnbounded,
  scanSourcesAsync as scanUnboundedAsync,
} from "../scripts/check-unbounded-list-maps";
import {
  findWholeListRows,
  scanSources as scanWhole,
  scanSourcesAsync as scanWholeAsync,
} from "../scripts/check-whole-list-rows";
import {
  createLineIndex,
  parseGalleryFileEntries,
  resolveWorkerCount,
  runInBoundedWorkers,
} from "../scripts/oxcAstWalk";

describe("oxcAstWalk line index, worker bounds, & UTF-16 parity", () => {
  test("matches TypeScript getLineAndCharacterOfPosition on LF, CRLF, CR, LS/PS, and astral emoji", () => {
    const text = 'const a = "😀";\r\nconst b = "⌘é";\rconst c = 1;\u2028const d = 2;\u2029const e = "🚀";\n';
    const sf = ts.createSourceFile("sample.ts", text, ts.ScriptTarget.Latest, false, ts.ScriptKind.TS);
    const idx = createLineIndex(text);
    for (let pos = 0; pos <= text.length; pos++) {
      const tsLine = sf.getLineAndCharacterOfPosition(pos).line;
      expect(idx.lineOf(pos)).toBe(tsLine);
      expect(idx.lineOf1(pos)).toBe(tsLine + 1);
    }
    for (let line = 0; line < 6; line++) {
      expect(idx.lineStart(line)).toBe(sf.getPositionOfLineAndCharacter(line, 0));
    }
  });

  test("resolveWorkerCount respects CMUX_WEB_AST_WORKERS, rejects malformed values, and clamps <= 1 to 1", () => {
    expect(resolveWorkerCount(10, 48, 8)).toBe(1);
    const expectedDefault = Math.max(1, Math.min(availableParallelism(), 8));
    const prev = process.env.CMUX_WEB_AST_WORKERS;
    try {
      process.env.CMUX_WEB_AST_WORKERS = "0";
      expect(resolveWorkerCount(1000, 48, 8)).toBe(1);
      process.env.CMUX_WEB_AST_WORKERS = "1";
      expect(resolveWorkerCount(1000, 48, 8)).toBe(1);
      process.env.CMUX_WEB_AST_WORKERS = "3";
      expect(resolveWorkerCount(1000, 48, 8)).toBe(3);
      process.env.CMUX_WEB_AST_WORKERS = "99";
      expect(resolveWorkerCount(1000, 48, 8)).toBe(8);
      for (const malformed of ["-1", "NaN", "2foo", "  "]) {
        process.env.CMUX_WEB_AST_WORKERS = malformed;
        expect(resolveWorkerCount(1000, 48, 8)).toBe(expectedDefault);
      }
    } finally {
      if (prev === undefined) delete process.env.CMUX_WEB_AST_WORKERS;
      else process.env.CMUX_WEB_AST_WORKERS = prev;
    }
  });

  test("runInBoundedWorkers rejects when a worker exits with code 0 without posting a result", async () => {
    const dir = mkdtempSync(join(tmpdir(), "wave26-silent-exit-"));
    const prev = process.env.CMUX_WEB_AST_WORKERS;
    try {
      const workerFile = join(dir, "silent-exit.mjs");
      // First worker exits cleanly with code 0 without posting; sibling stays open unless terminated.
      writeFileSync(
        workerFile,
        [
          'import { workerData } from "node:worker_threads";',
          "if (workerData.items[0] === 0) process.exit(0);",
          "setInterval(() => {}, 10000);",
        ].join("\n"),
      );
      process.env.CMUX_WEB_AST_WORKERS = "2";
      const items = Array.from({ length: 10 }, (_, i) => i);
      await expect(
        runInBoundedWorkers("silent-test", workerFile, items, (slice) => slice, { minItemsPerWorker: 4 }),
      ).rejects.toThrow(/exited before posting a result \(code 0\)/);
    } finally {
      if (prev === undefined) delete process.env.CMUX_WEB_AST_WORKERS;
      else process.env.CMUX_WEB_AST_WORKERS = prev;
      rmSync(dir, { recursive: true, force: true });
    }
  });
});

describe("Wave 26 oxc-parser ESTree / ChainExpression / Unicode parity", () => {
  test("check-surface-bypass handles astral emoji, CRLF, unicode escapes, and linear CSS parseRules", () => {
    const tsx = [
      'const header = "😀 title";',
      "export function Card() {",
      '  return <div title="native"><button>Go</button><\\u0062utton \\u0074itle="esc" /></div>;',
      "}",
    ].join("\r\n");
    expect(findJsxBypasses("pages/Card.tsx", tsx)).toEqual([
      { file: "pages/Card.tsx", line: 3, kind: "title-attribute" },
      { file: "pages/Card.tsx", line: 3, kind: "raw-button" },
      { file: "pages/Card.tsx", line: 3, kind: "raw-button" },
      { file: "pages/Card.tsx", line: 3, kind: "title-attribute" },
    ]);

    const css = [
      "/* multi\nline\ncomment */",
      '.shell[data-x="a;b{c}"] {',
      "  background: #fff;",
      "  border-radius: 8px;",
      "  box-shadow: 0 2px 8px rgba(0,0,0,0.2);",
      "}",
      "@keyframes spin { from { backdrop-filter: blur(4px); } }",
    ].join("\n");
    expect(parseRules(css).length).toBe(3);
    expect(findCssBypasses("pages/card.css", css)).toEqual([{ file: "pages/card.css", line: 7, kind: "own-shell" }]);

    // Ensure O(N) parseRules does not degrade on long declarations.
    const longVal = "a ".repeat(4000);
    const bigCss = `.box { background: ${longVal}; border-radius: 6px; box-shadow: 0 1px 2px #000; }\n`;
    const t0 = performance.now();
    const res = findCssBypasses("pages/big.css", bigCss);
    expect(res).toEqual([{ file: "pages/big.css", line: 1, kind: "own-shell" }]);
    expect(performance.now() - t0).toBeLessThan(200);
  });

  test("check-unbounded-list-maps handles ChainExpression, typed renderRow, computed keys, JSXFragment, and CRLF/emoji", () => {
    const file = join(import.meta.dir, "../src/pages/ChainList.tsx");
    const tsx = [
      'const emoji = "😀";',
      "type RowFn = (row: any) => any;",
      "export function List({ props, sessions, renderRow: keySym }: any) {",
      "  const a = props?.sessions?.map((s: any) => <>{s.id}</>);",
      "  const b = (props?.sessions)?.filter(Boolean).map((s: any) => <div key={s.id} />);",
      "  const c = props?.sessions?.slice(0, 5).map((s: any) => <div key={s.id} />);",
      '  const d = props?.["items"]?.map((i: any) => <span key={i} />);',
      "  const e = sessions.map((s: any) => () => <div>{s}</div>);",
      "  // visible-only-ok: tiny fixed badges",
      "  const f = sessions.map((s: any) => <span key={s} />);",
      "  const renderRow: RowFn = (row) => row.items.map((x: any) => <span key={x} />);",
      "  const computed = { [renderRow]: () => sessions.map((s: any) => <i key={s} />) };",
      "  const literalProp = { renderItem: () => sessions.map((s: any) => <b key={s} />) };",
      "  return <div>{a}{b}{c}{d}{e}{f}{renderRow}{computed}{literalProp}{keySym}</div>;",
      "}",
    ].join("\r\n");
    expect(findUnboundedListMaps(file, tsx)).toEqual([
      "src/pages/ChainList.tsx:4",
      "src/pages/ChainList.tsx:5",
      "src/pages/ChainList.tsx:7",
      "src/pages/ChainList.tsx:12",
    ]);
  });

  test("check-whole-list-rows handles ChainExpression, AssignmentPattern, RestElement, memo/forwardRef, and emoji", () => {
    const file = join(import.meta.dir, "../src/pages/ChainRow.tsx");
    const tsx = [
      'const emoji = "😀";',
      "export const SessionRow = memo(({ sessions = [], snapshot: { asks: a = [] } }: any) => {",
      "  const found = props?.sessions?.find((x: any) => x.id === 1);",
      "  const called = props?.sessions();",
      "  const snap = snapshot?.rows;",
      "  const { items: myItems } = useSyncExternalStore(sub, get);",
      "  return <div>{found}{called}{snap}{myItems}{a}{sessions}</div>;",
      "});",
    ].join("\r\n");
    expect(findWholeListRows(file, tsx)).toEqual([
      "src/pages/ChainRow.tsx:2",
      "src/pages/ChainRow.tsx:2",
      "src/pages/ChainRow.tsx:3",
      "src/pages/ChainRow.tsx:5",
      "src/pages/ChainRow.tsx:6",
    ]);
  });

  test("check-key-hints handles ChainExpression, LogicalExpression, +, TemplateLiteral, multiline JSXText, and ObjectPattern", () => {
    const tsx = [
      'const emoji = "😀";',
      "export function Demo(el: any, doc: any, cond: boolean, x: string, props: any) {",
      "  const { className: keycapAlias } = props;",
      "  const destructured = cx(({ myKeycap }: any) => myKeycap);",
      '  doc?.createElement("kbd");',
      '  el?.classList?.add("my-keycap");',
      '  el.textContent = (cond ? "ok" : "Press " + "⌘K") ?? "⌥X";',
      "  const ok = { [keycap]: true };",
      "  const bad = { className: { myKeycap: true } };",
      "  const multi = (",
      "    <span>",
      "      ⌘K",
      "    </span>",
      "  );",
      "  const allowedMulti = (",
      "    <span>",
      "      {/* key-hint-allow: documented example */}",
      "      ⌥Z",
      "    </span>",
      "  );",
      "  return <><kbd /><span>{`Go ${x} ⇧P`}</span><span>{/* empty */}</span><div className={`a ${x} foo-kbd`} />{keycapAlias}{destructured}{multi}{allowedMulti}</>;",
      "}",
    ].join("\r\n");
    const findings = keyHintFindings("pages/Demo.tsx", tsx);
    expect(findings.map((f) => `${f.line}:${f.what}`)).toEqual([
      '5:createElement("kbd")',
      '6:class "my-keycap"',
      '7:shortcut text "⌘K" assigned to textContent',
      '7:shortcut text "⌥X" assigned to textContent',
      '9:class "myKeycap"',
      '12:shortcut text "⌘K" in JSX',
      "21:<kbd> element",
      '21:shortcut text "Go  ⇧P" as a JSX child',
      '21:class "foo-kbd"',
    ]);
  });

  test("check-status-outside-dot handles regex-special repeat keys, templates, and emoji line offsets", () => {
    const r = rules(
      new Map([
        ["status.reconnecting.label", "Reconnecting…"],
        ["custom.a+b(c).label", "Reconnecting"],
      ]),
      ["reconnecting"],
    );
    const tsx = [
      'const emoji = "😀";',
      'const a = "status.reconnecting.label";',
      "const b = `custom.a+b(c).label`;",
    ].join("\r\n");
    expect(findInSource("pages/Status.tsx", tsx, r)).toEqual([
      { file: "pages/Status.tsx", line: 2, kind: "dot-key", key: "status.reconnecting.label" },
      {
        file: "pages/Status.tsx",
        line: 3,
        kind: "dot-words",
        key: "custom.a+b(c).label",
        item: "status.reconnecting.label",
      },
    ]);
  });

  test("check-cursor-loops handles astral emoji before line comments and triple-slash markers", () => {
    const src = [
      'const header = "😀⌘é";',
      "function ok(n: number) {",
      "  /// ends: n decrements to 0",
      "  // additional context comment",
      "  while (n > 0) n--;",
      "  // ends: breaks on first pass",
      "  do { break; } while (true);",
      "}",
      "function bad(n: number) {",
      "  while (n > 0) n--;",
      "  for (;;) break;",
      "}",
    ].join("\n");
    expect(findUnprovedLoops("rows/demo.ts", src)).toEqual([
      { file: "rows/demo.ts", line: 10, text: "while (n > 0) n--;" },
      { file: "rows/demo.ts", line: 11, text: "for (;;) break;" },
    ]);
  });

  test("check-transcript-icons handles astral emoji, CRLF, and unicode-escaped svg tags", () => {
    const tsx = [
      'const s = "😀 <svg>";',
      "export const A = () => <\\u0073vg><path /></svg>;",
      "export const B = () => <Svg />;",
    ].join("\r\n");
    expect(inlineSvgs("Demo.tsx", tsx)).toEqual([{ file: "Demo.tsx", line: 2 }]);
  });

  test("parseGalleryFileEntries extracts componentEntry metadata identically", () => {
    const src = [
      'const e = "😀";',
      "export default componentEntry({",
      '  id: "ui-button",',
      "  title: `Button`,",
      "  experimental: true,",
      '  covers: ["ui/Button.tsx#Button"],',
      "  variants: {",
      '    "zeta": { props: { size: "sm",\n disabled: true }, note: "Small" },',
      '    alpha: { props: { variant: "primary" } },',
      "  },",
      "});",
    ].join("\n");
    expect(parseGalleryFileEntries("/repo/src/ui/Button.gallery.tsx", src, "/repo/src")).toEqual([
      {
        id: "ui-button",
        title: "Button",
        file: "ui/Button.gallery.tsx",
        experimental: true,
        covers: ["ui/Button.tsx#Button"],
        variants: [
          { name: "alpha", props: '{ variant: "primary" }', note: null },
          { name: "zeta", props: '{ size: "sm", disabled: true }', note: "Small" },
        ],
      },
    ]);
  });

  test("bounded-worker async runners match serial runners identically across all worker-enabled checks", async () => {
    const dir = mkdtempSync(join(tmpdir(), "wave26-parity-"));
    try {
      // >= 256 files so resolveWorkerCount spawns real bounded workers even for findAllKeyHintsAsync (minItemsPerWorker=128).
      const prevWorkers = process.env.CMUX_WEB_AST_WORKERS;
      process.env.CMUX_WEB_AST_WORKERS = "2";
      try {
        for (let i = 0; i < 260; i++) {
          writeFileSync(
            join(dir, `Item${i}Row.tsx`),
            [
              `export function Item${i}Row({ sessions }: any) {`,
              `  return <button title="t"><kbd />{sessions.map((s: any) => <div key={s} />)}</button>;`,
              "}",
            ].join("\n"),
          );
        }
        expect(await findBypassesAsync(dir)).toEqual(findBypasses(dir));
        expect([...(await scanUnboundedAsync(dir)).entries()]).toEqual([...scanUnbounded(dir).entries()]);
        expect([...(await scanWholeAsync(dir)).entries()]).toEqual([...scanWhole(dir).entries()]);
        expect(await findAllKeyHintsAsync(dir)).toEqual(findAllKeyHints(dir));
      } finally {
        if (prevWorkers === undefined) delete process.env.CMUX_WEB_AST_WORKERS;
        else process.env.CMUX_WEB_AST_WORKERS = prevWorkers;
      }
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });
});
