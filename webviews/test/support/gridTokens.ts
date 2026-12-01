import { readFileSync } from "node:fs";
import path from "node:path";

/** The layout grid's custom properties (the generated `layout-grid` block of pages/shared/desktop.css,
 *  design/grid.md section 6), for a test that loads a surface's own CSS without the page's: a surface
 *  on the grid reads `--grid-*`, and without them its gaps, insets and widths fall back to nothing. */
export function gridTokenCss(): string {
  const css = readFileSync(path.resolve(import.meta.dir, "../../src/pages/shared/desktop.css"), "utf8");
  const start = css.indexOf("/* layout-grid:begin");
  const end = css.indexOf("/* layout-grid:end */");
  if (start < 0 || end < start) throw new Error("pages/shared/desktop.css has no layout-grid block");
  return css.slice(start, end);
}

/** Every top-level `:root { ... }` token block of pages/shared/desktop.css (the `--ds-*`, `--grid-*`,
 *  type and motion tokens), without its element rules, for a browser test that injects a surface's
 *  sheet (New Tab's screen.css, say) on a bare page: without it the tokenised gaps and insets resolve
 *  to nothing (#33751). */
export function designTokenCss(): string {
  const css = readFileSync(path.resolve(import.meta.dir, "../../src/pages/shared/desktop.css"), "utf8");
  const blocks = css.match(/^:root \{[\s\S]*?^\}/gm) ?? [];
  if (blocks.length === 0) throw new Error("pages/shared/desktop.css has no :root token blocks");
  return blocks.join("\n");
}

/** A px/ms token's value as its sheet defines it (`designTokenValue("--grid-half-step")` is "2px"), so a test
 *  asserts the token, not a hand-typed copy of its number (check-design-tokens.ts `token-copy`). */
export { designTokenValue } from "../../scripts/design-token-values";

/** A sheet with each fixed-spacing token (`var(--ds-space-fixed-2)`, #66225's value-equivalent swap)
 *  read back as the length it stands for, so a test that pins a source length ("4px each side of
 *  the dot") keeps checking the length, whichever of the two the sheet writes. */
export function withFixedSpacing(css: string): string {
  return css.replace(/var\(--ds-space-fixed-(\d+)\)/g, (whole, step: string) => {
    const value = designTokenValueOf(`--ds-space-fixed-${step}`);
    if (!value) throw new Error(`${whole}: no such fixed-spacing token in pages/shared/fixed-spacing.css`);
    return value;
  });
}

function designTokenValueOf(name: string): string | undefined {
  const css = readFileSync(path.resolve(import.meta.dir, "../../src/pages/shared/fixed-spacing.css"), "utf8");
  return new RegExp(`${name}:\\s*([^;]+);`).exec(css)?.[1]?.trim();
}
