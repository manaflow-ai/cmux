// What the stylesheets do under the pointer, for a copy of an element that never has one (paints.ts): every rule with `:hover`,
// with an attribute in its place, in a stylesheet of its own. No element of the page has the attribute, so nothing there changes.
const POINTED = "data-metal-hover";

const swapped = (css: string) => css.replaceAll(":hover", `[${POINTED}]`);

/** What stands before the braces of a rule that holds others. */
function head(rule: CSSRule): string {
  if (rule instanceof CSSMediaRule) return `@media ${rule.conditionText}`;
  if (rule instanceof CSSSupportsRule) return `@supports ${rule.conditionText}`;
  // Its layer is found by its name; one with none has its own place in the order, which a copy cannot have.
  if ("name" in rule && rule.cssText.startsWith("@layer")) return `@layer ${String(rule.name)}`;
  return rule.cssText.slice(0, rule.cssText.indexOf("{"));
}

function pointedRules(rules: CSSRuleList): string {
  let css = "";
  for (const rule of rules) {
    const inside = "cssRules" in rule ? (rule.cssRules as CSSRuleList) : undefined;
    if (rule instanceof CSSStyleRule) {
      if (rule.selectorText.includes(":hover")) css += swapped(rule.cssText);
      else if (inside?.length) {
        const nested = pointedRules(inside);
        if (nested) css += `${rule.selectorText}{${nested}}`;
      }
    } else if (inside?.length && !rule.cssText.startsWith("@keyframes")) {
      const nested = pointedRules(inside);
      if (nested) css += `${head(rule)}{${nested}}`;
    }
  }
  return css;
}

const read = new WeakMap<CSSStyleSheet, { rules: number; css: string }>();

function pointedIn(sheet: CSSStyleSheet): string {
  let rules: CSSRuleList;
  try {
    rules = sheet.cssRules;
  } catch {
    // Another origin's: not the page's own.
    return "";
  }
  const held = read.get(sheet);
  if (held?.rules === rules.length) return held.css;
  const css = pointedRules(rules);
  read.set(sheet, { rules: rules.length, css });
  return css;
}

let own: { sheet: CSSStyleSheet; css: string } | undefined;

/** Has the stylesheets of `doc` as they are now know the attribute. */
export function learnPointed(doc: Document): void {
  const { adoptedStyleSheets: adopted } = doc;
  if (!adopted || typeof CSSStyleSheet !== "function") return;
  const css = [...doc.styleSheets, ...adopted.filter((sheet) => sheet !== own?.sheet)].map(pointedIn).join("");
  if (own && own.css === css && adopted.includes(own.sheet)) return;
  own ??= { sheet: new CSSStyleSheet(), css: "" };
  own.sheet.replaceSync(css);
  own.css = css;
  if (!adopted.includes(own.sheet)) doc.adoptedStyleSheets = [...adopted, own.sheet];
}

/** Puts the pointer on `node`, a copy inside `root`, or takes it off again. */
export function setPointed(node: Element, root: Element, on: boolean): void {
  // A name chip lights only once the pointer moved on it (conversation/AgentTag.tsx).
  node.toggleAttribute("data-pointed", on);
  for (let at: Element | null = node; at && root.contains(at); at = at.parentElement) at.toggleAttribute(POINTED, on);
}
