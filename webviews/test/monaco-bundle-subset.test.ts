// Guards the trimmed Monaco feature and Monarch language imports used by MonacoFilePane and the
// standalone Editor page:
// 1. Neither page pulls `features/register.all.js` or `basic-languages/monaco.contribution.js`.
// 2. Every Monarch language reachable from MonacoFilePane's EXT_LANG is registered.
// 3. Every Monaco editor action referenced by Editor's keys.ts and nativeEditorMenu.ts that
//    `features/register.all.js` registers remains present in the standalone editor's feature set.
import { expect, test } from "bun:test";
import * as esbuild from "esbuild";
import { existsSync, readFileSync } from "node:fs";
import path from "node:path";
import { EXT_LANG } from "../src/pages/files/MonacoFilePane";

const webviewsRoot = path.resolve(import.meta.dir, "..");
const monacoDefsDir = path.join(webviewsRoot, "node_modules/monaco-editor/esm/vs/languages/definitions");

test("MonacoFilePane and Editor view do not pull register.all or all basic-languages", () => {
  const filesPane = readFileSync(path.join(webviewsRoot, "src/pages/files/MonacoFilePane.tsx"), "utf8");
  const editorView = readFileSync(path.join(webviewsRoot, "src/pages/editor/view.ts"), "utf8");
  for (const [label, source] of [
    ["MonacoFilePane.tsx", filesPane],
    ["editor/view.ts", editorView],
  ] as const) {
    expect(source, label).not.toContain("monaco-editor/features/register.all.js");
    expect(source, label).not.toContain("monaco-editor/basic-languages/monaco.contribution.js");
  }
});

test("monacoLanguages.ts registers every Monarch definition reachable from EXT_LANG", () => {
  const languagesSrc = readFileSync(path.join(webviewsRoot, "src/pages/files/monacoLanguages.ts"), "utf8");
  const imported = new Set(
    [...languagesSrc.matchAll(/monaco-editor\/languages\/definitions\/([^/]+)\/register\.js/g)].map((m) => m[1]),
  );
  // `cpp` registers both `c` and `cpp` in Monaco's language definitions.
  const aliasToDef: Record<string, string> = { c: "cpp" };
  const expected = new Set<string>();
  for (const langId of new Set(Object.values(EXT_LANG))) {
    const def = aliasToDef[langId] ?? langId;
    if (existsSync(path.join(monacoDefsDir, def, "register.js"))) {
      expected.add(def);
    }
  }
  expect([...imported].sort()).toEqual([...expected].sort());
});

test("standalone Editor feature set retains every action registered by register.all", async () => {
  const keysSrc = readFileSync(path.join(webviewsRoot, "src/pages/editor/keys.ts"), "utf8");
  const menuSrc = readFileSync(path.join(webviewsRoot, "src/pages/editor/nativeEditorMenu.ts"), "utf8");
  const actionIds = [
    ...new Set([
      ...[...keysSrc.matchAll(/"([a-zA-Z0-9_.]+)"/g)].map((m) => m[1]),
      ...[...menuSrc.matchAll(/"([a-zA-Z0-9_.]+)"/g)].map((m) => m[1]),
    ]),
  ].filter(
    (id) =>
      !id.startsWith("cmux.") &&
      !id.startsWith("doc.") &&
      (id.includes(".") || ["cursorUndo", "cursorRedo", "closeFindWidget", "undo", "redo"].includes(id)),
  );

  const bundleText = async (code: string) => {
    const result = await esbuild.build({
      stdin: { contents: code, resolveDir: webviewsRoot, loader: "ts" },
      bundle: true,
      format: "esm",
      outfile: "/tmp/monaco-subset-check.js",
      write: false,
      loader: { ".ttf": "dataurl", ".css": "css" },
    });
    return result.outputFiles.find((f) => f.path.endsWith(".js"))?.text ?? "";
  };

  const [allText, subsetText] = await Promise.all([
    bundleText(
      `import * as m from "monaco-editor/editor/editor.api.js";\nimport "monaco-editor/features/register.all.js";\nexport default m;\n`,
    ),
    bundleText(
      [
        `import * as m from "monaco-editor/editor/editor.api.js";`,
        `import "./src/pages/editor/monacoSingleFileFeatures";`,
        `import "monaco-editor/features/format/register.js";`,
        `import "monaco-editor/features/quickCommand/register.js";`,
        `import "monaco-editor/features/quickHelp/register.js";`,
        `import "monaco-editor/features/snippet/register.js";`,
        `import "monaco-editor/editor/contrib/suggest/browser/suggestController.js";`,
        `export default m;`,
      ].join("\n"),
    ),
  ]);

  const missing = actionIds.filter((id) => allText.includes(id) && !subsetText.includes(id));
  expect(missing).toEqual([]);
});
