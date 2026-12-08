// The detector for a test's browser bundle built without a named format. `Bun.build` defaults to esm,
// whose top-level names are bare declarations; a page that runs it as a classic script (addScriptTag
// with content, or an inline <script>) puts each one on window. Base UI's `addEventListener(target,
// type, listener)` helper then replaced window.addEventListener, the pane's i18n called
// window.addEventListener("languagechange", ...) as it loaded, and the bundle threw before it set
// window.mount: every updated-card-native-glass and updated-card-preview-reads-whole test failed with
// "window.mount is not a function". "iife" keeps a bundle's names in its own scope; a test that
// turns an esm bundle's exports into globals on purpose says format: "esm".
import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { relative, resolve } from "node:path";

const webviews = resolve(import.meta.dir, "..");

function testFiles(): string[] {
  const patterns = ["test/**/*.{ts,tsx}", "src/**/*.test.{ts,tsx}"];
  return patterns
    .flatMap((p) => [...new Bun.Glob(p).scanSync({ cwd: webviews })])
    .filter((f) => !f.includes("node_modules") && f !== "test/browser-bundle-format-lint.test.ts"); // its own samples
}

/// Each `Bun.build({ ... })` options object with target "browser" and no `format`, as file:line.
export function unnamedFormats(file: string, source: string): string[] {
  const found: string[] = [];
  for (const match of source.matchAll(/Bun\.build\(\s*\{/g)) {
    let at = match.index! + match[0].length;
    for (let depth = 1; depth > 0 && at < source.length; at++) {
      if (source[at] === "{") depth++;
      else if (source[at] === "}") depth--;
    }
    const options = source.slice(match.index!, at);
    if (/target:\s*"browser"/.test(options) && !/\bformat\b/.test(options)) {
      found.push(`${file}:${source.slice(0, match.index!).split("\n").length}`);
    }
  }
  return found;
}

test("every browser bundle a test builds names its format", () => {
  const bad = testFiles().flatMap((f) =>
    unnamedFormats(relative(webviews, resolve(webviews, f)), readFileSync(resolve(webviews, f), "utf8")),
  );
  expect(bad, 'add format: "iife" (a classic script) or format: "esm" (a module you load as one)').toEqual([]);
});

test("the detector sees an unnamed format and passes a named one", () => {
  expect(unnamedFormats("a.ts", 'await Bun.build({ entrypoints: [e], target: "browser" });')).toEqual(["a.ts:1"]);
  expect(unnamedFormats("a.ts", 'await Bun.build({ entrypoints: [e], format: "iife", target: "browser" });')).toEqual(
    [],
  );
  expect(unnamedFormats("a.ts", 'await Bun.build({ entrypoints: [e], format, target: "browser" });')).toEqual([]);
  expect(unnamedFormats("a.ts", 'await Bun.build({ entrypoints: [e], target: "bun" });')).toEqual([]);
});
