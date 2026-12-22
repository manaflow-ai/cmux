import { Glob } from "bun";
import { describe, expect, test } from "bun:test";
import { transformSync } from "esbuild";
import { readFileSync } from "node:fs";
import path from "node:path";
import postcss from "postcss";
import config from "../postcss.config.mjs";
import { snapshotCss } from "../scripts/agent-pane/snapshotCss.mjs";
import { gateCssSync, splitTopLevelCssBlocks } from "../scripts/postcss/cssBlocks.mjs";
import focusRingGate from "../scripts/postcss/focusRingGate.mjs";
import keyListSubjects from "../scripts/postcss/keyListSubjects.mjs";
import splitHasLists from "../scripts/postcss/splitHasLists.mjs";
import { shadowSelector } from "../src/agent-session/acpmux/chatSnapshot/shared";

const webviewsDir = path.resolve(import.meta.dir, "..");

/** Unoptimized reference implementation of snapshotCss for exact differential parity checks. */
function referenceSnapshotCss(css: string): string {
  const namesStandIn = (selector: string) => {
    let depth = 0;
    for (const char of selector.trim()) {
      if (char === "[" || char === "(") depth += 1;
      else if (char === "]" || char === ")") depth -= 1;
      else if (depth === 0 && /[\s>+~]/.test(char)) return false;
    }
    return true;
  };
  const namesHost = (selector: string) => /(^|[\s,>+~(]):host(?![-\w])/.test(selector);
  const stillTiming =
    /^(-webkit-)?(transition(-[a-z-]+)?|animation-(duration|delay|iteration-count|timing-function))$/i;
  const out = postcss.root();
  const hostVars = new Set<string>();
  const parsed = postcss.parse(css);
  parsed.walkRules((rule) => {
    if (!rule.selectors.some(namesHost)) return;
    rule.walkDecls(/^--/, (decl) => {
      if (decl.parent === rule) hostVars.add(decl.prop);
    });
  });
  parsed.walkRules((rule) => {
    const ancestors: postcss.AtRule[] = [];
    for (let parent = rule.parent; parent && parent.type !== "root"; parent = parent.parent) {
      if (parent.type !== "atrule") return;
      if (/keyframes$/i.test(parent.name)) return;
      ancestors.unshift(parent);
    }
    const selectors = rule.selectors
      .map(shadowSelector)
      .filter((next, at) => next !== rule.selectors[at] && !next.includes(":focus"));
    if (selectors.length === 0) return;
    const copy = rule.clone({ selectors });
    if (selectors.every(namesStandIn)) {
      copy.walkDecls(/^--/, (decl) => {
        decl.remove();
      });
    }
    copy.walkDecls((decl) => {
      if (decl.parent === copy && stillTiming.test(decl.prop) && !decl.important) decl.remove();
    });
    if (!copy.nodes?.length) return;
    let into: postcss.Container = out;
    for (const atRule of ancestors) {
      const shell = atRule.clone({ nodes: [] });
      into.append(shell);
      into = shell;
    }
    into.append(copy);
  });
  if (hostVars.size > 0)
    out.append(
      postcss.rule({
        selector: ":host",
        nodes: [...hostVars].sort((a, b) => a.localeCompare(b)).map((prop) => postcss.decl({ prop, value: "inherit" })),
      }),
    );
  return transformSync(out.toString(), { loader: "css", minify: true }).code;
}

describe("perf-wave33: splitTopLevelCssBlocks & gateCssSync", () => {
  test("matches full postcss(config.plugins) byte-for-byte on tricky Tailwind v4, url(), comment, and sentinel cases", () => {
    const cases = [
      // Top-level Tailwind v4 arbitrary-value backslash escapes
      ".foo\\{bar\\}:focus-visible{opacity:1;outline:2px solid red}",
      ".a\\;b:focus-visible{opacity:1;outline:2px solid red}",
      ".before\\:content-\\[\\\x27x\\\x27\\]{color:red}.btn:focus-visible{opacity:1;outline:2px solid red}",
      '.x{background:url("x.png" /* ) }{ */)}.y:focus-visible{color:blue}',
      ".x{background:url(a\\)b.png)}.y:is(.a, .b){color:blue}",
      ".üurl\\(x\\){color:red}.btn:focus-visible{outline:1px solid}",
      // Non-root formatting (preceded by plain rule, @charset, or comments)
      '/* header */\n@charset "utf-8";\n.plain { color: red }\n.host:has(.a), .other { color: blue }\n.tail { margin: 0 }',
      ".plain{color:red}.host:has(.a),.other{color:blue}.tail{margin:0}",
      // First-child split rule at offset 0 (no sentinel prepended)
      ".host:has(.a), .other { color: blue }\n.plain { color: red }",
      "/* head */\n.host:has(.a), .other { color: blue }",
      // Sentinel collision in input CSS
      ".__cmux_gate_sep__{color:red}\n.btn:focus-visible{outline:1px solid}\n.__cmux_gate_sep_1__{color:green}\n:is(.a,.b){color:blue}",
      // Mixed :focus-visible + :is() + :where() + :has() across @media and @layer
      "@layer base { .a { color: red } :is(.x, .y) { color: green } }\n@media (hover: hover) { .row:has(:focus-visible), .row:hover { opacity: 1 } }",
      // Plain CSS with no matching pseudo-classes
      ".a { color: red }\n.b { color: blue }\n/* trailing */",
      // Trailing comment containing a trigger marker
      ".a { color: red }\n.b:focus-visible { outline: 1px solid }\n/* :focus-visible */",
    ];
    const full = postcss(config.plugins);
    for (const css of cases) {
      expect(gateCssSync(css, config.plugins, "test.css")).toBe(
        full.process(css, { from: "test.css", map: false }).css,
      );
    }
  });

  test("matches full postcss for subset plugin lists", () => {
    const css = [
      ".plain { color: red }",
      ":is(.a, .b) { color: green }",
      ".box:has(.x), .box:focus-visible { outline: 2px solid }",
      ":where(.c, .d) { opacity: 0.5 }",
    ].join("\n");
    const subsets = [[focusRingGate(), splitHasLists()], [keyListSubjects()], [focusRingGate()], [splitHasLists()]];
    for (const plugins of subsets) {
      const expected = postcss(plugins).process(css, { from: "subset.css", map: false }).css;
      expect(gateCssSync(css, plugins, "subset.css")).toBe(expected);
    }
  });

  test("fails closed to full PostCSS when an unknown plugin is included", () => {
    const customPlugin: postcss.Plugin = {
      postcssPlugin: "custom-test-plugin",
      Rule(rule) {
        if (rule.selector === ".plain") rule.selector = ".rewritten";
      },
    };
    const css = ".plain { color: red }";
    expect(gateCssSync(css, [...config.plugins, customPlugin], "custom.css")).toBe(".rewritten { color: red }");
  });

  test("returns null from splitTopLevelCssBlocks and preserves PostCSS syntax errors on malformed CSS", () => {
    const unclosedComment = ".a { color: red } /* unclosed";
    const unclosedBrace = ".a { color: red";
    const extraCloseBrace = ".a { color: red } }";
    const unclosedUrl = '.a { background: url("x.png"';
    expect(splitTopLevelCssBlocks(unclosedComment)).toBeNull();
    expect(splitTopLevelCssBlocks(unclosedBrace)).toBeNull();
    expect(splitTopLevelCssBlocks(extraCloseBrace)).toBeNull();
    expect(splitTopLevelCssBlocks(unclosedUrl)).toBeNull();
    for (const bad of [unclosedComment, unclosedBrace, extraCloseBrace]) {
      expect(() => gateCssSync(bad, config.plugins, "bad.css")).toThrow();
    }
  });

  test("matches full postcss(config.plugins) byte-for-byte on every webviews/src/**/*.css file", () => {
    const full = postcss(config.plugins);
    let checked = 0;
    for (const file of new Glob("src/**/*.css").scanSync({ cwd: webviewsDir })) {
      const from = path.join(webviewsDir, file);
      const raw = readFileSync(from, "utf8");
      const got = gateCssSync(raw, config.plugins, from);
      const expected = full.process(raw, { from, map: false }).css;
      if (got !== expected) throw new Error(`gateCssSync mismatch on ${file}`);
      checked += 1;
    }
    expect(checked).toBeGreaterThan(20);
  });
});

describe("perf-wave33: snapshotCss parity", () => {
  test("matches unoptimized PostCSS reference across root, host, focus, comments, layers, and Tailwind escapes", () => {
    const cases = [
      // Plain rules with no root/host
      ".a { color: red } .b { opacity: 0.5 }",
      // Tailwind-escaped selector followed by :root and @media/:layer rules
      '.foo\\{bar\\}{color:red}:root{--a:1;color:blue}@layer base{@media (prefers-color-scheme:dark){html[data-theme="dark"] .card{color:white;transition:opacity 100ms}}}',
      // Comment containing :focus right before :root must NOT drop the rule
      "/* :focus */ :root .box { color: red }",
      // Single-selector :focus rule dropped; comma-listed mixed rule keeps non-focus selector
      ":root:focus-visible .a { outline: 1px solid } .x:focus, html .b { color: green }",
      // :host:focus still registers custom properties for :host inherit emission
      ":host:focus { --host-only: 1px } :host, :root { --shared: 2px } body .item { margin: 4px }",
      // Nested @supports + @keyframes (keyframes must be ignored)
      "@keyframes spin { from { opacity: 0 } to { opacity: 1 } } @supports (color: oklch(0 0 0)) { body { background: black; animation-duration: 1s } }",
    ];
    for (const css of cases) {
      expect(snapshotCss(css)).toBe(referenceSnapshotCss(css));
    }
  });

  test("fails closed and throws on malformed CSS without root/host tokens", () => {
    expect(() => snapshotCss(".a { color: red")).toThrow();
  });
});
