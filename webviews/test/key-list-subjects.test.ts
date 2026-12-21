// LIST-SUBJECT (scripts/postcss/keyListSubjects.mjs): no stylesheet ships a selector whose subject is only an
// `:is(...)` or `:where(...)` list. An engine files such a rule as universal and tries it on every element it
// styles; with a key it tries the rule only on the elements that have the key.
//
// The detector: every stylesheet under src/ through the build's postcss plugins, then Lightning CSS minified at
// Vite's default build targets, has no selector the pass would still rewrite, and no `:has` list the minifier wrapped.
import { describe, expect, test } from "bun:test";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { Glob } from "bun";
import { JSDOM } from "jsdom";
import { transform } from "lightningcss";
import postcss from "postcss";
import config from "../postcss.config.mjs";
import { gateCssSync } from "../scripts/postcss/cssBlocks.mjs";
import keyListSubjects, { keyedListSubject } from "../scripts/postcss/keyListSubjects.mjs";

const webviews = path.resolve(import.meta.dir, "..");
const v = (major: number, minor = 0) => (major << 16) | (minor << 8);
const VITE_TARGETS = { chrome: v(111), edge: v(111), firefox: v(114), safari: v(16, 4), ios_saf: v(16, 4) };

/** True when `selector` is one `:is(...)` around a list with a `:has(` in it: the minifier's wrap (HAS-LIST). */
function isWrappedHasList(selector: string): boolean {
  if (!selector.startsWith(":is(") || !selector.includes(":has(")) return false;
  let depth = 0;
  for (let at = 0; at < selector.length; at += 1) {
    if (selector[at] === "(") depth += 1;
    else if (selector[at] === ")" && --depth === 0) return at === selector.length - 1;
  }
  return false;
}

const keyed = (css: string) => postcss([keyListSubjects()]).process(css, { from: undefined }).css;

function shipped(css: string, from: string): string {
  const built = gateCssSync(css, config.plugins, from);
  return transform({
    code: Buffer.from(built),
    filename: from,
    minify: true,
    targets: VITE_TARGETS,
    errorRecovery: true,
  }).code.toString();
}

describe("key-list-subjects", () => {
  test("a list subject is written once per argument, with the argument as its key", () => {
    expect(keyedListSubject(":is(.a, .b)")).toEqual([":where(.a):is(.a, .b)", ":where(.b):is(.a, .b)"]);
    expect(keyedListSubject(".p > :is(.a,#b):hover")).toEqual([
      ".p > :where(.a):is(.a,#b):hover",
      ".p > :where(#b):is(.a,#b):hover",
    ]);
    expect(keyedListSubject(':root:is([data-m="off"], [data-m="low"]) :is(.u, .v)::before')).toEqual([
      ':root:is([data-m="off"], [data-m="low"]) :where(.u):is(.u, .v)::before',
      ':root:is([data-m="off"], [data-m="low"]) :where(.v):is(.u, .v)::before',
    ]);
    // A complex argument keeps its whole text: its own subject is the key.
    expect(keyedListSubject(":is(.x > .y, .z):not(.q)")).toEqual([
      ":where(.x > .y):is(.x > .y, .z):not(.q)",
      ":where(.z):is(.x > .y, .z):not(.q)",
    ]);
  });

  test("a :where list has no specificity to keep, so each argument stands alone", () => {
    expect(keyedListSubject(".p :where(.a, .b):hover")).toEqual([".p :where(.a):hover", ".p :where(.b):hover"]);
  });

  test("a subject with a key of its own, or a list with an argument that has none, is left alone", () => {
    for (const selector of [
      ".k:is(.a, .b)",
      "button:is(.a, .b)",
      "[data-x]:is(.a, .b)",
      ":is(.a, .b) .k",
      ":is(:hover, :focus-visible)",
      ":is(.a, :hover)",
      ":is(.a, *)",
      // A test of the class text is no key: nearly every element has a class.
      ':is([class$="-row"], [class*="-row "])',
      ":is(.a)",
      "&:is(.a, .b)",
      "::before:is(.a, .b)",
      ":not(:is(.a, .b))",
      ".a:has(:is(.b, .c))",
      ":is(.a, .b",
      // A nesting `&` in an argument names the parent: outside the list it would name it twice.
      ":where(&.a, .b)",
      ":is(& .a, .b)",
    ])
      expect(keyedListSubject(selector)).toBeUndefined();
  });

  test("a rule with a rule nested in it is left alone, and the nested rule is keyed by its own subject", () => {
    const css = ":is(.a, .b) { color: red; &:hover { color: blue; } }";
    const out = postcss([keyListSubjects()]).process(css, { from: undefined }).css;
    expect(out).toBe(css);
    // A rule with only declarations and an at-rule in it is still keyed.
    const keyed = postcss([keyListSubjects()]).process(":is(.a, .b) { @media (width > 1px) { color: red; } }", {
      from: undefined,
    }).css;
    expect(keyed).toContain(":where(.a):is(.a, .b)");
  });

  test("brackets, strings and escapes inside a selector are not cut", () => {
    expect(keyedListSubject(':is([data-a="x, y)"], .b\\:c)')).toEqual([
      ':where([data-a="x, y)"]):is([data-a="x, y)"], .b\\:c)',
      ':where(.b\\:c):is([data-a="x, y)"], .b\\:c)',
    ]);
  });

  test("the rule keeps its place and its declarations, and other selectors of its list stay", () => {
    expect(keyed(".x, :is(.a, .b) { color: red } .y { color: blue }")).toBe(
      ".x, :where(.a):is(.a, .b), :where(.b):is(.a, .b) { color: red } .y { color: blue }",
    );
    expect(keyed("@media (min-width: 1px) { :where(.a, .b) { color: red } }")).toBe(
      "@media (min-width: 1px) { :where(.a), :where(.b) { color: red } }",
    );
    expect(keyed("@keyframes k { from { color: red } }")).toBe("@keyframes k { from { color: red } }");
  });

  test("the keyed selectors match the elements the list matched", () => {
    const dom = new JSDOM(
      '<div class="p"><i class="a"></i><i class="b k"></i><i id="c"></i><i class="x"><b class="y"></b></i><b class="z q"></b><b></b></div>',
    );
    const all = [...dom.window.document.querySelectorAll("*")];
    for (const selector of [":is(.a, .b)", ".p > :is(.a, #c)", ":is(.x > .y, .z):not(.q)", ".p :where(.a, .y)"]) {
      const rewritten = keyedListSubject(selector)!.join(", ");
      expect(all.map((element) => element.matches(rewritten))).toEqual(all.map((element) => element.matches(selector)));
      expect(all.some((element) => element.matches(selector))).toBe(true);
    }
  });

  test("the minifier leaves the keyed selectors as written", () => {
    const out = shipped(":is(.a, .b) { color: red } .p :where(.c, .d):hover { color: blue }", "a.css");
    expect(out).toBe(
      ":where(.a):is(.a,.b),:where(.b):is(.a,.b){color:red}.p :where(.c):hover,.p :where(.d):hover{color:#00f}",
    );
  });

  test("a keyed list that holds a :has is written one rule per selector, so the minifier wraps nothing", () => {
    const out = shipped(":is(.a, .b):has(> .c:hover) { color: red }", "a.css");
    const selectors: string[] = [];
    postcss.parse(out).walkRules((rule) => {
      selectors.push(rule.selector);
    });
    expect(selectors).toEqual([":where(.a):is(.a,.b):has(>.c:hover)", ":where(.b):is(.a,.b):has(>.c:hover)"]);
  });

  test("the joined sheets of the bundle scripts go through the same plugins (gate-css.mjs)", () => {
    const dir = mkdtempSync(path.join(tmpdir(), "key-list-subjects-"));
    try {
      const file = path.join(dir, "pane.css");
      writeFileSync(file, ".p > :is(.a, .b) { color: red }\n");
      const run = Bun.spawnSync(["bun", path.join(webviews, "scripts/postcss/gate-css.mjs"), file]);
      expect(run.exitCode).toBe(0);
      expect(readFileSync(file, "utf8")).toBe(
        ".p > :where(.a):is(.a, .b), .p > :where(.b):is(.a, .b) { color: red }\n",
      );
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test("the pass leaves no list subject it can key, and no wrapped :has list, in a stylesheet under src", () => {
    const found: string[] = [];
    let rules = 0;
    for (const file of new Glob("src/**/*.css").scanSync({ cwd: webviews })) {
      const from = path.join(webviews, file);
      const out = shipped(readFileSync(from, "utf8"), from);
      if (!out.includes(":is(") && !out.includes(":where(") && !out.includes(":has(")) continue;
      postcss.parse(out).walkRules((rule) => {
        rules += 1;
        if (isWrappedHasList(rule.selector)) found.push(`${file}: wrapped: ${rule.selector.slice(0, 160)}`);
        for (const selector of rule.selectors)
          if (keyedListSubject(selector)) found.push(`${file}: list subject: ${selector.slice(0, 160)}`);
      });
    }
    expect(rules).toBeGreaterThan(1000);
    expect(found).toEqual([]);
  });
});
