import { describe, expect, test } from "bun:test";
import {
  carryAllowances,
  changedFilesFromEnv,
  filterBaselineForFiles,
  findDesignTokenViolationsAsync,
  findTokenOnlyViolations,
  fixStylesheet,
  isFixableMotionStep,
  isPinnedToken,
  hasRawColor,
  inlineStyleFindings,
  isOutsideScale,
  parseScopedFiles,
  ratchetErrors,
  resolveScopedFilesForCli,
  tokenLiteralKind,
  tokenOnlyFindings,
  tokenOnlyKind,
  tsTokenCopies,
  scriptMotionFindings,
  motionLiteralsInText,
  motionScaleMatchers,
} from "../scripts/check-design-tokens";
import { designTokenValue, designTokens, GLOBAL_TOKEN_SHEETS, tokenFor } from "../scripts/design-token-values";

describe("design token ratchet", () => {
  test.each([
    ["padding", "var(--ds-space-1) 13px", true],
    ["padding", "var(--ds-space-1) 12px", false],
    ["gap", "var(--ds-space-2, 7px)", true],
    ["gap", "var(--ds-space-2, 8px)", false],
    ["height", "var(--ds-control-compact, 13px)", true],
    ["height", "var(--ds-control-compact, 24px)", false],
    ["gap", "var(--ds-space-2)", false],
    ["gap", "6px", true],
    ["gap", "8px", false],
  ] as const)("checks %s: %s", (property, value, outside) => {
    expect(isOutsideScale(property, value)).toBe(outside);
  });

  test("checks literals next to a token in calc", () => {
    expect(isOutsideScale("gap", "calc(var(--ds-space-2) + 2px)")).toBe(true);
    expect(isOutsideScale("gap", "calc(var(--ds-space-2) + 4px)")).toBe(false);
  });

  test("reads calc(N * var(--ui-px, 1px)) as N on the scale, not its 1px fallback", () => {
    expect(isOutsideScale("gap", "calc(8 * var(--ui-px, 1px))")).toBe(false);
    expect(isOutsideScale("padding-inline", "calc(8 * var(--ui-px, 1px)) calc(12 * var(--ui-px))")).toBe(false);
    expect(isOutsideScale("height", "calc(28 * var(--ui-px, 1px))")).toBe(false);
    expect(isOutsideScale("padding", "calc(6 * var(--ui-px, 1px))")).toBe(true);
    expect(isOutsideScale("height", "calc(34 * var(--ui-px, 1px))")).toBe(true);
  });

  test("rejects a new declaration in a previously clean bucket", () => {
    const errors = ratchetErrors(new Map([["src.css\tspacing\tgap", 1]]), new Map());
    expect(errors).toHaveLength(1);
    expect(errors[0]).toContain("new design token violation");
  });

  test("requires a baseline shrink after a violation is removed", () => {
    const errors = ratchetErrors(new Map([["src.css\theight\theight", 1]]), new Map([["src.css\theight\theight", 2]]));
    expect(errors).toHaveLength(1);
    expect(errors[0]).toContain("baseline can shrink");
  });

  test("accepts an unchanged baseline", () => {
    expect(
      ratchetErrors(new Map([["src.css\tspacing\tpadding", 2]]), new Map([["src.css\tspacing\tpadding", 2]])),
    ).toEqual([]);
  });

  test.each([
    ["color", "#fff", "color"],
    ["background", "rgba(0, 0, 0, 0.5)", "color"],
    ["border", "1px solid oklch(0.7 0.1 250)", "color"],
    ["box-shadow", "0 1px 0 color-mix(in srgb, #fff 6%, transparent)", "color"],
    ["color", "var(--cv-fg)", undefined],
    ["color", "var(--cv-fg, #fff)", undefined],
    ["background", "rgb(var(--accent-rgb) / 0.5)", undefined],
    ["background", "color-mix(in srgb, var(--cv-fg) 10%, transparent)", undefined],
    ["mask-image", "linear-gradient(#000, transparent)", undefined],
    ["--cv-fg", "#fff", undefined],
    ["margin", "6px 0", "spacing"],
    ["margin-top", "-4px", undefined],
    ["inset", "0 40px", undefined],
    ["top", "3px", "spacing"],
    ["border-radius", "7px", "radius"],
    ["border-radius", "5px", "radius"],
    ["border-radius", "8px 8px 0 0", undefined],
    ["border-radius", "999px", undefined],
    ["border-radius", "var(--cmux-menu-highlight-radius)", undefined],
    ["font-weight", "500", "font-weight"],
    ["font-weight", "700", "font-weight"],
    ["font-weight", "bold", "font-weight"],
    ["font-weight", "600", undefined],
    ["font-weight", "var(--weight-strong)", undefined],
    ["transition", "opacity 120ms", "duration"], // motion-allow: scanner fixture, a raw literal
    ["transition", "opacity var(--cmux-motion-micro) var(--cmux-ease-out)", undefined],
    ["transition", "opacity var(--cmux-motion-micro) ease-out", "easing"],
    ["animation-duration", "0s", undefined],
    ["animation-timing-function", "cubic-bezier(0.2, 0.8, 0.2, 1)", "easing"],
    ["transition", "transform var(--cmux-motion-standard) linear", undefined],
    ["transition", "all var(--cmux-motion-micro) var(--cmux-ease-out)", "transition-all"],
    ["transition", "opacity var(--cmux-motion-micro), all var(--cmux-motion-micro)", "transition-all"],
    ["transition-property", "all", "transition-all"],
    ["transition-property", "opacity, transform", undefined],
    ["transition", "background-color var(--cmux-motion-micro) var(--cmux-ease-out)", undefined],
  ] as const)("token literal %s: %s", (property, value, kind) => {
    expect(tokenLiteralKind(property, value)).toBe(kind);
  });

  test("a colour function composing a token is not a raw literal", () => {
    expect(hasRawColor("rgb(127 127 127 / 0.15)")).toBe(true);
    expect(hasRawColor("url(#mask) var(--x)")).toBe(false);
  });

  test("reads TSX inline style objects like the same CSS", () => {
    const source = `const A = () => <div style={{ padding: 6, marginTop: 4, borderRadius: open ? 7 : 8, color: "#123456", fontWeight: 500, transition: "opacity var(--cmux-motion-micro)", "--x": "#fff" }} />;`;
    expect(inlineStyleFindings("a.tsx", source).map((f) => [f.kind, f.property, f.value])).toEqual([
      ["spacing", "padding", "6px"],
      ["radius", "border-radius", "7px"],
      ["color", "color", "#123456"],
      ["font-weight", "font-weight", "500"],
    ]);
    expect(inlineStyleFindings("a.tsx", `<div style={{ gap: 8, borderRadius: 999, fontWeight: 600 }} />`)).toEqual([]);
  });

  test("scans asserted style objects and right-hand || fallbacks", () => {
    const source = `const A = () => <div style={({ color: customColor || "#fff", marginTop: customMargin || 6 } as React.CSSProperties)} />;`;
    expect(inlineStyleFindings("asserted.tsx", source).map((f) => [f.kind, f.property, f.value])).toEqual([
      ["color", "color", "#fff"],
      ["spacing", "margin-top", "6px"],
    ]);
  });

  // cmux#39380 moved the settle 265 -> 180 ms by hand in 14 files: a script reads the generated scale.
  test("a script that hand-types a motion-scale step or curve is a motion-literal", () => {
    const source = [
      "const FOLD_MS = 180;", // motion-allow: fixture
      "el.animate(k, { duration: 120 });", // motion-allow: fixture
      'const css = "opacity 0.08s cubic-bezier(0.16, 1, 0.3, 1)";', // motion-allow: fixture
      "expect(fold.durationMs).toBe(240);", // motion-allow: fixture
      'const ok = "var(--cmux-motion-settle, 180ms)"; const wait = 180; const n = 90;', // motion-allow: fixture
      "// motion-allow: a debounce",
      "const DEBOUNCE_MS = 120;",
    ].join("\n");
    expect(scriptMotionFindings("a.ts", source).map((f) => [f.line, f.property, f.value])).toEqual([
      [1, "number", "180"],
      [2, "number", "120"],
      [3, "string", "0.08s"], // motion-allow: fixture
      [3, "string", "cubic-bezier(0.16, 1, 0.3, 1)"], // motion-allow: fixture
      [4, "number", "240"],
    ]);
  });

  // cmux#44271 review: the detector hard-coded 80/120/180/240 and the two curves, so a scale change in
  // motion-scale.json left it flagging retired values and missing new ones. It reads the JSON now.
  test("the motion-literal values follow motion-scale.json, not a copy in the detector", () => {
    const moved = motionScaleMatchers({
      steps: [{ ms: 90 }, { ms: 140 }],
      easeOut: [0.2, 0, 0.4, 1],
      settle: { ms: 200, bezier: [0.1, 0.9, 0.2, 1] },
      send: { ms: 0, ease: [0.1, 0.9, 0.2, 1] },
    });
    const text = [
      "90ms 0.14s 200 ms",
      "180ms 0ms", // motion-allow: a retired step, which the moved scale no longer flags
      "cubic-bezier(0.2, 0, 0.4, 1) cubic-bezier(0.1,0.9,0.2,1)",
      "cubic-bezier(0, 0, 0.58, 1)", // motion-allow: the retired ease-out, no longer flagged
    ].join(" ");
    expect([...moved.ms].sort((a, b) => a - b)).toEqual([90, 140, 200]);
    expect(motionLiteralsInText(text, moved)).toEqual([
      "90ms",
      "0.14s",
      "200 ms",
      "cubic-bezier(0.2, 0, 0.4, 1)",
      "cubic-bezier(0.1,0.9,0.2,1)",
    ]);
  });

  test("a new token literal fails, an allowlisted one passes, and a fixed one must shrink the baseline", () => {
    const id = "x.css\tcolor\tcolor\t#fff";
    expect(ratchetErrors(new Map([[id, 1]]), new Map())[0]).toContain("new design token violation");
    expect(ratchetErrors(new Map([[id, 1]]), new Map([[id, 1]]))).toEqual([]);
    expect(ratchetErrors(new Map(), new Map([[id, 1]]))[0]).toContain("baseline can shrink");
  });
});

// Token-only surfaces (check-design-tokens.ts TOKEN_ONLY_FILES): the unread marker and the jump
// pair are built from tokens alone (cmuxterm-hq docs/handbook/feature-thrown-in-without-design.md).
describe("token-only surfaces", () => {
  test.each([
    ["--cv-since-tint", "var(--cmux-status-unread, #3982f5)", "a colour literal"],
    ["color", "rgba(0, 0, 0, 0.4)", "a colour literal"],
    ["transition", "opacity 120ms ease-out", "a duration literal"], // motion-allow: scanner fixture, a raw literal
    ["transition", "opacity var(--agent-motion-in, 120ms) var(--agent-ease-out)", "a duration literal"], // motion-allow: scanner fixture, a raw literal
    ["transition", "opacity var(--agent-motion-in) cubic-bezier(0, 0, 0.58, 1)", "an easing literal"], // motion-allow: scanner fixture, a raw literal
    ["border-radius", "6px", "a radius that is not a token"],
  ] as const)("refuses %s: %s", (property, value, why) => {
    expect(tokenOnlyKind(property, value)).toBe(why);
  });

  test.each([
    ["color", "var(--unread-accent-text)"],
    ["--unread-wash", "color-mix(in srgb, var(--agent-text) 6%, transparent)"],
    ["transition", "opacity var(--agent-motion-calm) var(--agent-ease-out)"],
    ["border-radius", "var(--ds-radius-control)"],
    ["border-top", "var(--cmux-hairline-ring) solid var(--unread-accent)"],
  ] as const)("accepts %s: %s", (property, value) => {
    expect(tokenOnlyKind(property, value)).toBeUndefined();
  });

  test("a component's colour literal is refused outside comments only", () => {
    const source = `// #3982f5 in a comment\nconst style = { color: "#3982f5" };\n`;
    const findings = tokenOnlyFindings("x.tsx", source);
    expect(findings.map((finding) => finding.line)).toContain(2);
    expect(findings.some((finding) => finding.line === 1)).toBe(false);
  });

  test("the unread marker and the jump pair use tokens only", () => {
    expect(findTokenOnlyViolations().map((f) => `${f.file}:${f.line} ${f.property}: ${f.value}`)).toEqual([]);
  });
});

describe("token copies (a px/ms literal a named token already holds)", () => {
  test("reads single-valued :root px/ms tokens from the sheets", () => {
    expect(designTokenValue("--grid-half-step")).toBe("2px");
    expect(designTokenValue("--cmux-motion-quick")).toMatch(/^[0-9]+ms$/);
    // Defined with calc() (scales with the interface), so it is no single value.
    expect(() => designTokenValue("--grid-pill")).toThrow();
  });

  test("names the token for a value in its own family only", () => {
    expect(tokenFor("ui/x.css", "2px", "spacing", ".x", false)?.name).toBe("--grid-half-step");
    // 18px is the composer radius, never a gap.
    expect(tokenFor("ui/x.css", "18px", "spacing", ".x", false)).toBeUndefined();
    expect(tokenFor("ui/x.css", "14px", "radius", ".card", false)?.name).toBe("--ds-radius-card");
    // A component's token names only that component's values.
    expect(tokenFor("ui/x.css", "18px", "radius", ".card", false)).toBeUndefined();
    expect(tokenFor("ui/x.css", "0px", "spacing", ".x", false)).toBeUndefined();
  });

  test("a sheet's own token reaches only files under its folder", () => {
    const local = designTokens().find((token) => token.name === "--find-pill-height");
    expect(local?.surface).toBe("ui");
    expect(tokenFor("pages/feed/x.css", "34px", "size", ".find-pill", false)).toBeUndefined();
  });

  test("finds asserted and inline-style copies in tests and galleries, not other strings", () => {
    const findings = tsTokenCopies(
      "ui/x.test.tsx",
      [
        'expect(getComputedStyle(bar).gap).toBe("2px");',
        'expect(style.gap).not.toBe("2px");',
        'if (style.paddingTop !== "2px") throw new Error("x");',
        'const label = "2px";',
        'expect(rail.style.left).toBe("2px");',
        'expect(style.gap).toBe("8px");',
        'const el = <div style={{ gap: "2px", "--x": "2px" }} />;',
      ].join("\n"),
    );
    expect(findings.map((finding) => [finding.line, finding.property, finding.token])).toEqual([
      [1, "expect", "--grid-half-step"],
      [2, "expect", "--grid-half-step"],
      [3, "compare", "--grid-half-step"],
      [7, "style", "--grid-half-step"],
    ]);
  });

  test("a new copy is refused with the token to use", () => {
    const [finding] = tsTokenCopies("../test/x.test.ts", 'expect(style.gap).toBe("2px");');
    const id = ["../test/x.test.ts", "token-copy", "expect", "2px"].join("\t");
    const errors = ratchetErrors(new Map([[id, 1]]), new Map(), [finding!]);
    expect(errors[0]).toContain("new design token violation");
    expect(errors[1]).toContain('designTokenValue("--grid-half-step")');
  });
});

describe("design token --fix", () => {
  // The step values come from the tokens, so this file holds no motion literal of its own.
  const micro = designTokenValue("--cmux-motion-micro");
  const ms = (token: string) => Number.parseFloat(designTokenValue(token));
  const standardSeconds = `.${ms("--cmux-motion-standard") / 10}s`;
  const settle = `${ms("--cmux-motion-standard")}ms`;

  test("a motion step becomes its token, its fallback written as the scale writes it; px literals stay", () => {
    const sheet = [
      `.row { transition: opacity ${micro} ease, transform ${standardSeconds} ease-out; }`,
      ".card { border-radius: 10px; }",
      `.settle { transition: transform ${settle} var(--cmux-ease-settle); }`,
      `.gap { gap: 10px; transition: opacity var(--x, ${micro}) ease; }`,
      `@keyframes spin { from { transition: opacity ${micro}; } }`,
    ].join("\n");
    const { text, swaps } = fixStylesheet(sheet);
    expect(swaps).toBe(2);
    expect(text.split("\n")).toEqual([
      `.row { transition: opacity var(--cmux-motion-micro, ${micro}) ease, transform var(--cmux-motion-standard, ${designTokenValue("--cmux-motion-standard")}) ease-out; }`,
      ".card { border-radius: 10px; }",
      `.settle { transition: transform ${settle} var(--cmux-ease-settle); }`,
      `.gap { gap: 10px; transition: opacity var(--x, ${micro}) ease; }`,
      `@keyframes spin { from { transition: opacity ${micro}; } }`,
    ]);
  });

  test("tokens a density scale, a look or a component sets again are never written in", () => {
    // A look may tune a motion step (#56348) and the scale restates it under off/reduced: not pinned, still fixable.
    expect(isPinnedToken("--cmux-motion-micro")).toBe(false);
    expect(isFixableMotionStep("--cmux-motion-micro")).toBe(true);
    expect(isFixableMotionStep("--cmux-motion-settle")).toBe(false);
    expect(isPinnedToken("--surface-card-radius")).toBe(true);
    for (const token of ["--grid-half-step", "--ds-radius-card", "--cmux-focus-ring-width", "--cmux-motion-settle"])
      expect(isPinnedToken(token)).toBe(false);
  });

  test("a rewritten declaration's allowance moves to its new value one for one", () => {
    const at = (kind: "duration" | "easing", value: string) => ({
      file: "a.css",
      kind,
      selector: ".a",
      property: "transition",
      value,
      line: 3,
    });
    const oldValue = `opacity ${micro} ease`;
    const newValue = `opacity var(--cmux-motion-micro, ${micro}) ease`;
    const id = (kind: string, value: string) => ["a.css", kind, "transition", value].join("\t");
    const moved = carryAllowances(
      new Map([[id("duration", oldValue), 2]]),
      [at("duration", oldValue)],
      [at("easing", newValue)],
    );
    expect([...moved]).toEqual([
      [id("duration", oldValue), 1],
      [id("easing", newValue), 1],
    ]);
    // No allowance to carry: nothing is added.
    expect(carryAllowances(new Map(), [at("duration", oldValue)], [at("easing", newValue)]).size).toBe(0);
  });

  test("TS/TSX pre-filters preserve comment, hex-number and escape-sequence findings", () => {
    const standardMs = ms("--cmux-motion-standard");
    const halfStep = designTokenValue("--grid-half-step");
    const halfStepNum = Number.parseFloat(halfStep);

    // Comment/parens between `style` and `{{` still reach inlineStyleFindings; variable `style={s}` skips cleanly.
    expect(inlineStyleFindings("a.tsx", `const x = <div style /* c */ ={{ padding: 5 }} />;`)).toHaveLength(1);
    expect(
      inlineStyleFindings("a.tsx", `const x = <div style={({ padding: 5 } as React.CSSProperties)} />;`),
    ).toHaveLength(1);
    expect(inlineStyleFindings("a.tsx", `const x = <div style={styles} className="plain" />;`)).toHaveLength(0);

    // Escaped px literal and leading-newline whitespace in a test still reach tsTokenCopies.
    const escapedPx = String.raw`expect(el.style.gap).toBe("${halfStepNum}\u0070x");`;
    expect(tsTokenCopies("../test/a.test.ts", escapedPx)).toHaveLength(1);
    const paddedPx = String.raw`expect(el.style.gap).toBe("\n${halfStepNum}px");`;
    expect(tsTokenCopies("../test/a.test.ts", paddedPx)).toHaveLength(1);
    expect(tsTokenCopies("../test/a.test.ts", `expect(el.textContent).toBe("ok");`)).toHaveLength(0);

    // Escaped ms string, newline-prefixed ms string, and hex numeric literal bound to *_MS still reach scriptMotionFindings.
    const escapedMs = String.raw`const css = "transition: opacity ${standardMs}\u006ds";`;
    expect(scriptMotionFindings("a.ts", escapedMs)).toHaveLength(1);
    const newlineMs = String.raw`const css = "foo\n${standardMs}ms";`;
    expect(scriptMotionFindings("a.ts", newlineMs)).toHaveLength(1);
    const hexDuration = `const FOLD_MS = 0x${standardMs.toString(16)};`;
    expect(scriptMotionFindings("a.ts", hexDuration)).toHaveLength(1);
    expect(scriptMotionFindings("a.ts", `export interface Config { duration: number; }`)).toHaveLength(0);
  });

  test("--files scopes checks and baseline rows to the requested files only", async () => {
    expect(parseScopedFiles(["--update-baseline"])).toBeUndefined();
    expect(parseScopedFiles(["--files", "does-not-exist.ts"])).toEqual([]);

    const scoped = parseScopedFiles(["--files", "src/agent-session/acpmux/streamReveal.ts"]);
    expect(scoped).toHaveLength(1);
    expect(scoped![0]).toEndWith("src/agent-session/acpmux/streamReveal.ts");

    const commaScoped = parseScopedFiles([
      "--files=src/agent-session/acpmux/streamReveal.ts,test/design-tokens.test.ts",
    ]);
    expect(commaScoped).toHaveLength(2);

    const fullBaseline = new Map([
      ["agent-session/acpmux/addAccount.css\tspacing\tgap\t5px", 2],
      ["agent-session/acpmux/streamReveal.ts\tmotion-literal\tnumber\t120", 1],
    ]);
    const filtered = filterBaselineForFiles(fullBaseline, new Set(["agent-session/acpmux/streamReveal.ts"]));
    expect([...filtered.keys()]).toEqual(["agent-session/acpmux/streamReveal.ts\tmotion-literal\tnumber\t120"]);

    // Scoped scan of a clean TS file returns zero findings without touching base-red CSS sheets.
    const violations = await findDesignTokenViolationsAsync(scoped);
    expect(violations).toEqual([]);
  });

  test("CMUX_WEB_LINT_CHANGED_FILES scopes PR runs and falls back on global, CSS, deleted, or unreadable inputs", async () => {
    const { mkdtempSync, rmSync, writeFileSync } = await import("node:fs");
    const { tmpdir } = await import("node:os");
    const { dirname, join } = await import("node:path");
    const { fileURLToPath } = await import("node:url");
    const webviewsRoot = join(dirname(fileURLToPath(import.meta.url)), "..");
    const dir = mkdtempSync(join(tmpdir(), "design-tokens-changed-"));
    try {
      // Normalized leading ./ and Windows backslashes resolve cleanly regardless of cwd.
      const listTs = join(dir, "ts.txt");
      writeFileSync(
        listTs,
        "./webviews/src/agent-session/acpmux/streamReveal.ts\nwebviews\\test\\design-tokens.test.ts\nREADME.md\n",
      );
      const scoped = changedFilesFromEnv(listTs);
      expect(scoped).toHaveLength(2);
      expect(scoped![0]).toEndWith("src/agent-session/acpmux/streamReveal.ts");
      expect(scoped![1]).toEndWith("test/design-tokens.test.ts");

      // Empty list returns [] (no files to scan).
      const listEmpty = join(dir, "empty.txt");
      writeFileSync(listEmpty, "\n");
      expect(changedFilesFromEnv(listEmpty)).toEqual([]);

      // Unreadable / directory / missing path fails open to full scan (undefined).
      expect(changedFilesFromEnv(dir)).toBeUndefined();
      expect(changedFilesFromEnv(join(dir, "does-not-exist.txt"))).toBeUndefined();

      // Baseline, schema, package/lockfile, and every GLOBAL_TOKEN_SHEETS entry trigger full scan.
      for (const globalFile of [
        "webviews/scripts/design-tokens-baseline.jsonl",
        "webviews/scripts/check-design-tokens.ts",
        "schemas/motion-scale/motion-scale.json",
        "webviews/package.json",
        "webviews/bun.lock",
        ...GLOBAL_TOKEN_SHEETS.map((sheet) => `webviews/src/${sheet}`),
      ]) {
        const p = join(dir, "global.txt");
        writeFileSync(p, `${globalFile}\n`);
        expect(changedFilesFromEnv(p)).toBeUndefined();
      }

      // Any edited .css sheet under webviews/ (even without --* custom property definitions) falls back to full scan.
      const listCss = join(dir, "css.txt");
      writeFileSync(listCss, "webviews/src/agent-session/acpmux/addAccount.css\n");
      expect(changedFilesFromEnv(listCss)).toBeUndefined();

      // Deleted/renamed-away files under webviews/src/ or webviews/test/ (baselined or token-only) fall back to full scan.
      const listDeletedSrc = join(dir, "deleted-src.txt");
      writeFileSync(listDeletedSrc, "webviews/src/agent-session/deleted-baselined-file.tsx\n");
      expect(changedFilesFromEnv(listDeletedSrc)).toBeUndefined();

      const listDeletedTest = join(dir, "deleted-test.txt");
      writeFileSync(listDeletedTest, "webviews/test/deleted-token-only.test.ts\n");
      expect(changedFilesFromEnv(listDeletedTest)).toBeUndefined();

      // --update-baseline and --fix ignore CMUX_WEB_LINT_CHANGED_FILES.
      expect(resolveScopedFilesForCli(["--update-baseline"], listTs).scopedFiles).toBeUndefined();
      expect(resolveScopedFilesForCli(["--fix"], listTs).scopedFiles).toBeUndefined();
      expect(resolveScopedFilesForCli([], listTs).scopedFiles).toHaveLength(2);

      // Combining --files with --update-baseline exits non-zero.
      const badCombo = Bun.spawnSync(
        [
          "bun",
          "scripts/check-design-tokens.ts",
          "--files",
          "src/agent-session/acpmux/streamReveal.ts",
          "--update-baseline",
        ],
        { cwd: webviewsRoot, stdout: "pipe", stderr: "pipe" },
      );
      expect(badCombo.exitCode).toBe(1);
      expect(badCombo.stderr.toString()).toContain("Cannot combine --files with --update-baseline");
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });
});
