import { afterAll, expect, test } from "bun:test";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";

const directory = mkdtempSync(join(tmpdir(), "cmux-perf-rule-"));
afterAll(() => rmSync(directory, { recursive: true, force: true }));
const config = resolve(import.meta.dir, "../scripts/lint/perf-footguns.json");
const vp = resolve(import.meta.dir, "../node_modules/.bin/vp");

type Diagnostic = { filename: string; code: string };

function lint(files: string[]): Diagnostic[] {
  const result = Bun.spawnSync([vp, "lint", "--config", config, "--format", "json", ...files], {
    cwd: resolve(import.meta.dir, ".."),
    stdout: "pipe",
    stderr: "pipe",
  });
  const output = new TextDecoder().decode(result.stdout);
  return (JSON.parse(output) as { diagnostics: Diagnostic[] }).diagnostics;
}

// [name, code, loop findings, read-after-write findings]
const cases = [
  [
    // #33624's base: each row measured between its siblings' writes.
    "rows measured and placed one by one",
    "export function place(rows: HTMLElement[]) { for (const row of rows) { const h = row.offsetHeight; row.style.top = `${h}px`; } }",
    1,
    0,
  ],
  [
    "per-item callback reads and writes",
    "export function fit(rows: HTMLElement[]) { rows.forEach((row) => { row.classList.add('fit'); row.getBoundingClientRect(); }); }",
    1,
    0,
  ],
  [
    "reads first, then writes",
    "export function place(rows: HTMLElement[]) { const hs = rows.map((row) => row.offsetHeight); rows.forEach((row, i) => { row.style.top = `${hs[i]}px`; }); }",
    0,
    0,
  ],
  [
    "a loop that only reads",
    "export function total(rows: HTMLElement[]) { let t = 0; for (const row of rows) t += row.getBoundingClientRect().height; return t; }",
    0,
    0,
  ],
  [
    "a style write assigned, not read",
    "export function size(rows: HTMLElement[]) { for (const row of rows) row.style.height = '10px'; }",
    0,
    0,
  ],
  [
    // #34711's base: the hover card wrote its place, then read its own rect.
    "one read after a write",
    "export function show(card: HTMLElement) { card.style.top = '4px'; return card.getBoundingClientRect(); }",
    0,
    1,
  ],
  [
    "a write-only loop, then a read",
    "export function size(rows: HTMLElement[], list: HTMLElement) { for (const row of rows) row.style.height = '10px'; return list.offsetHeight; }",
    0,
    1,
  ],
  [
    "one read before a write",
    "export function show(card: HTMLElement) { const r = card.getBoundingClientRect(); card.style.top = `${r.top}px`; }",
    0,
    0,
  ],
] as const;

test("the lint engine flags layout reads interleaved with writes, per item and in one turn", () => {
  const files = cases.map(([, code], index) => {
    const file = join(directory, `${index}.ts`);
    writeFileSync(file, code);
    return file;
  });
  const diagnostics = lint(files);
  for (const [index, [name, , loop, after]] of cases.entries()) {
    const own = diagnostics.filter((d) => d.filename.endsWith(`/${index}.ts`));
    expect(
      own.filter((d) => d.code.includes("layout-thrash-in-loop")),
      name,
    ).toHaveLength(loop);
    expect(
      own.filter((d) => d.code.includes("layout-read-after-write")),
      name,
    ).toHaveLength(after);
  }
}, 30_000);

test("putting Session Info's section reorder back to a read per section fails the loop rule", () => {
  const path = "src/agent-session/acpmux/session-info/SessionInfoGroup.tsx";
  const text = readFileSync(resolve(import.meta.dir, "..", path), "utf8");
  // The pre-guard shape: each section's offsetTop read inside the loop that restyles them.
  const mutation = text
    .replace(/const measured = Array\.from\([\s\S]*?\}\)\);\n/, "")
    .replace(
      "for (const { node, top, shift } of measured) {",
      'for (const node of root.querySelectorAll<HTMLElement>(":scope > [data-slot]")) { const top = node.offsetTop; const shift = drawnShift(node);',
    );
  expect(mutation).not.toBe(text);
  const file = join(directory, "SessionInfoGroup.tsx");
  writeFileSync(file, mutation);
  expect(lint([file]).some((d) => d.code.includes("layout-thrash-in-loop"))).toBe(true);
  expect(lint([resolve(import.meta.dir, "..", path)]).some((d) => d.code.includes("layout-thrash-in-loop"))).toBe(
    false,
  );
}, 30_000);

test("the dev server's save-time lint reads vp lint's JSON report", async () => {
  const { perfLintFindings } = await import("../dev-server/perfLint");
  const file = join(directory, "save.ts");
  writeFileSync(file, cases[0][1]);
  const result = Bun.spawnSync([vp, "lint", "--config", config, "--format", "json", file], {
    cwd: resolve(import.meta.dir, ".."),
    stdout: "pipe",
  });
  const findings = perfLintFindings(new TextDecoder().decode(result.stdout));
  expect(findings.map((f) => f.rule)).toEqual(["cmux-perf/layout-thrash-in-loop"]);
  expect(findings[0]?.line).toBe(1);
  expect(perfLintFindings("not json")).toEqual([]);
  // No filename (a file removed between save and lint) or no list: findings, never a throw that ends the server.
  expect(perfLintFindings(JSON.stringify({ diagnostics: [{ message: "gone" }] }))).toEqual([
    { file: "(no file)", line: 0, rule: "parse", message: "gone" },
  ]);
  expect(perfLintFindings(JSON.stringify({ diagnostics: null }))).toEqual([]);
  expect(perfLintFindings("null")).toEqual([]);
}, 30_000);

test("save-time lint reports incomplete JSX without stopping the dev server", async () => {
  const { perfLintFindings } = await import("../dev-server/perfLint");
  const file = join(directory, "incomplete.tsx");
  writeFileSync(file, "export const Preview = () => <fieldset></div>;\n");
  const result = Bun.spawnSync([vp, "lint", "--config", config, "--format", "json", file], {
    cwd: resolve(import.meta.dir, ".."),
    stdout: "pipe",
  });
  const findings = perfLintFindings(new TextDecoder().decode(result.stdout));
  expect(findings).toHaveLength(1);
  expect(findings[0]?.rule).toBe("parse");
  expect(findings[0]?.line).toBe(1);
  expect(findings[0]?.message).toContain("Expected corresponding JSX closing tag");
});

test("building an Intl formatter points at the shared cache (src/ui/intl.ts)", () => {
  const sources = [
    // The pre-cache shape of compactTokens (turnTokensModel.ts): a formatter per turn footer.
    [
      "export const compact = (l: string, n: number) => new Intl.NumberFormat(l, { notation: 'compact' }).format(n);",
      1,
    ],
    ["export const day = (at: number) => new Intl.DateTimeFormat(undefined, { month: 'short' }).format(at);", 1],
    // timestampText's default locale: a constructor per call too.
    ["export const zone = () => new Intl.DateTimeFormat().resolvedOptions().timeZone;", 1],
    ["export const has = typeof Intl.Segmenter === 'function';", 0],
    ["import { intl } from './intl'; export const compact = (n: number) => intl.NumberFormat('en').format(n);", 0],
    // toLocale*String with an options object constructs an ephemeral formatter per call; bare/locale-only is allowed.
    ["export const fmt = (n: number) => n.toLocaleString('en-US', { maximumFractionDigits: 1 });", 1],
    [
      "export const hhmm = (ms: number) => new Date(ms).toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' });",
      1,
    ],
    ["export const day = (d: Date) => d.toLocaleDateString('en-US', { dateStyle: 'medium' });", 1],
    ["export const bare = (n: number) => n.toLocaleString();", 0],
    ["export const locOnly = (n: number) => n.toLocaleString('en-US');", 0],
    ["export const undefOpts = (n: number) => n.toLocaleString('en-US', undefined);", 0],
  ] as const;
  const files = sources.map(([code], index) => {
    const file = join(directory, `intl-${index}.ts`);
    writeFileSync(file, code);
    return file;
  });
  const diagnostics = lint(files);
  for (const [index, [code, expected]] of sources.entries()) {
    const own = diagnostics.filter((d) => d.filename.endsWith(`/intl-${index}.ts`));
    expect(
      own.filter((d) => d.code.includes("no-intl-construct")),
      code,
    ).toHaveLength(expected);
  }
  const shared = lint([resolve(import.meta.dir, "../src/ui/intl.ts")]);
  expect(shared.filter((d) => d.code.includes("no-intl-construct"))).toHaveLength(0);
}, 30_000);

test("raw-source pre-filters still catch unicode-escaped identifiers and skip clean files", () => {
  const escapedIntl = join(directory, "escaped-intl.ts");
  writeFileSync(escapedIntl, "export const fmt = () => new \\u0049ntl.NumberFormat('en');\n");
  const escapedLayout = join(directory, "escaped-layout.ts");
  writeFileSync(
    escapedLayout,
    "export function thrash(rows: HTMLElement[]) { for (const row of rows) { const h = row.\\u006fffsetHeight; row.style.top = `${h}px`; } }\n",
  );
  const cleanFile = join(directory, "clean-fast-skip.ts");
  writeFileSync(cleanFile, "export const sum = (xs: number[]) => xs.reduce((a, b) => a + b, 0);\n");
  const diagnostics = lint([escapedIntl, escapedLayout, cleanFile]);
  expect(
    diagnostics.filter((d) => d.filename.endsWith("/escaped-intl.ts") && d.code.includes("no-intl-construct")),
  ).toHaveLength(1);
  expect(
    diagnostics.filter((d) => d.filename.endsWith("/escaped-layout.ts") && d.code.includes("layout-thrash-in-loop")),
  ).toHaveLength(1);
  expect(diagnostics.filter((d) => d.filename.endsWith("/clean-fast-skip.ts"))).toHaveLength(0);
}, 30_000);
