// Each row in the composer's hat lines up with the header above it and the prompt below it: its mark
// centres in +'s box, and its words start at the prompt's x (cmux#68791; the person: "why are these not
// aligned"). The line grid's base rules take `.acpmux-running-tray:not([data-crown])`, so the later
// column-alignment rules must carry at least that specificity to override the 14 px flush-left box and
// its `14px + gap` margin. Two guards:
//  - statically, the highest-specificity rule winning for `.acpmux-running-tray:not([data-crown])` sets
//    the shared `--acpmux-tray-lead-box` width/centering on `.acpmux-lineage__icon` and the matching
//    `margin-left` on `.acpmux-summary-text`;
//  - in the browser lane (hat-line-icon-column.browser.test.ts), the hat header, line row and composer +
//    share one glyph centre and one text x at wide and narrow widths.
import { describe, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import path from "node:path";

const subagentsCSS = readFileSync(
  path.resolve(import.meta.dir, "../src/agent-session/acpmux/subagents/subagents.css"),
  "utf8",
);

interface CssRule {
  selector: string;
  body: string;
  order: number;
}

/** Top-level rules (outside @container / @media blocks) in source order. */
function topLevelRules(source: string): CssRule[] {
  const text = source.replace(/\/\*[\s\S]*?\*\//g, "");
  const out: CssRule[] = [];
  let depth = 0;
  let start = 0;
  let selector = "";
  let order = 0;
  for (let i = 0; i < text.length; i++) {
    const ch = text[i]!;
    if (ch === "{") {
      if (depth === 0) {
        selector = text.slice(start, i).trim();
        start = i + 1;
      }
      depth++;
    } else if (ch === "}") {
      depth--;
      if (depth === 0) {
        const body = text.slice(start, i);
        if (!selector.startsWith("@")) out.push({ selector, body, order: order++ });
        start = i + 1;
      }
    }
  }
  return out;
}

/** Class/attribute/pseudo-class specificity count (IDs are 0 here), expanding :not(...) arguments. */
function classSpecificity(selector: string): number {
  const expanded = selector.replace(/:not\(([^)]*)\)/g, " $1 ");
  const classes = expanded.match(/\.[A-Za-z0-9_-]+/g)?.length ?? 0;
  const attrs = expanded.match(/\[[^\]]+\]/g)?.length ?? 0;
  return classes + attrs;
}

const declared = (body: string, prop: string) =>
  body.match(new RegExp(`(?:^|[;\\s])${prop}\\s*:\\s*([^;]+)`))?.[1]?.trim();

/** Winning declaration for `prop` across rules whose selector matches a non-crown tray line button child. */
function winningDecl(rules: CssRule[], childClass: string, prop: string): string | undefined {
  let winner: { spec: number; order: number; value: string } | undefined;
  const re = new RegExp(
    `^\\.acpmux-running-tray(?::not\\(\\[data-crown\\]\\))?\\s+\\.acpmux-agent-line__button\\s*>\\s*\\.${childClass}$`,
  );
  for (const rule of rules) {
    const value = declared(rule.body, prop);
    if (value === undefined) continue;
    for (const part of rule.selector.split(",").map((s) => s.trim())) {
      if (!re.test(part)) continue;
      const spec = classSpecificity(part);
      if (!winner || spec > winner.spec || (spec === winner.spec && rule.order > winner.order)) {
        winner = { spec, order: rule.order, value };
      }
    }
  }
  return winner?.value;
}

describe("hat line rows keep the header and composer columns", () => {
  const rules = topLevelRules(subagentsCSS);

  test("line icon box wins over the 14 px base rule with --acpmux-tray-lead-box", () => {
    expect(winningDecl(rules, "acpmux-lineage__icon", "width")).toBe("var(--acpmux-tray-lead-box)");
    expect(winningDecl(rules, "acpmux-lineage__icon", "justify-content")).toBe("center");
  });

  test("line summary text wins over the 14 px base margin with --acpmux-tray-lead-box + --acpmux-tray-lead-gap", () => {
    expect(winningDecl(rules, "acpmux-summary-text", "margin-left")).toBe(
      "calc(var(--acpmux-tray-lead-box) + var(--acpmux-tray-lead-gap) + var(--acpmux-tray-indent, 0px))",
    );
  });

  test("joined borderless running tray draws the seam divider above the composer", () => {
    const composerStatesCSS = readFileSync(
      path.resolve(import.meta.dir, "../src/agent-session/acpmux/composerStates.css"),
      "utf8",
    );
    const match = composerStatesCSS.match(
      /\.acpmux-running-tray\[data-card\]:not\(\[data-crown\]\):has\(\+\s*\.acpmux-composer\)::after\s*\{([^}]*)\}/,
    );
    expect(match, "tray-composer seam ::after rule").not.toBeNull();
    expect(match![1]).toMatch(/border-top:\s*var\(--cmux-hairline,\s*0\.5px\)\s+solid\s+var\(--acpmux-dock-edge/);
  });
});
