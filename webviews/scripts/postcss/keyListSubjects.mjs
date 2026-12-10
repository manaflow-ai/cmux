// LIST-SUBJECT: a selector whose subject is only a list, `:is(.a, .b)` or `:where(.a, .b)`, is written once per
// argument with that argument as its key: `:where(.a):is(.a, .b), :where(.b):is(.a, .b)`.
//
// A style engine files each rule under one key of its subject compound (the last compound: an id, a class, an
// attribute or a tag) and tries on an element only the rules filed under that element's own keys. A list of two or
// more arguments has no single key, so WebKit (the app's web view) and Chromium both file the rule as universal and
// try it on every element they style. Measured with 3,000 such rules that match nothing on 6,000 new elements:
// 533 ms per style pass in WebKit and 278 ms in Chromium, against 8 ms and 3 ms for the same rules with a key. The
// pane's stylesheets held about 330 of them, and a transcript row that mounts during a scroll paid for each.
//
// The rewrite is the same selector for the cascade:
//   - `:where(a)` adds no specificity, so `:where(a):is(a, b)` keeps the specificity of `:is(a, b)`, and
//     `:where(a)` alone keeps the zero of `:where(a, b)`;
//   - an element matches `:where(a):is(a, b)` when it matches `a`, so the selectors together match what the list
//     matched;
//   - they stay one rule, so its place in the order does not change.
// Both engines take the key of a `:where()` or `:is()` that holds one selector. Lightning CSS (the minifier) leaves
// the result as written.
//
// Left alone: a subject that already has a key outside the list (`.k:is(.a, .b)`), a list with an argument that has
// no key of its own (`:is(:hover, :focus-visible)`: one selector of the result would still be universal), and a
// nested selector that names its parent (`&`). A test of the class text (`[class$="-row"]`) counts as no key:
// nearly every element has a class, so each argument would be tried on nearly every element.
//
// Detector: test/key-list-subjects.test.ts builds every stylesheet under src/ through this config and Lightning CSS
// at Vite's targets, and fails on a selector that still has a list for its subject.

/** Where each part of `text` cut at its top-level `separators` starts and ends (outside parentheses, brackets and strings). */
function topLevelCuts(text, separators) {
  const cuts = [];
  let depth = 0;
  let from = 0;
  let quote = "";
  for (let at = 0; at < text.length; at += 1) {
    const char = text[at];
    if (char === "\\") at += 1;
    else if (quote) {
      if (char === quote) quote = "";
    } else if (char === '"' || char === "'") quote = char;
    else if (char === "(" || char === "[") depth += 1;
    else if (char === ")" || char === "]") depth -= 1;
    else if (depth === 0 && separators.includes(char)) {
      cuts.push([from, at]);
      from = at + 1;
    }
  }
  cuts.push([from, text.length]);
  return cuts;
}

const splitTopLevel = (text, separators) => topLevelCuts(text, separators).map(([from, to]) => text.slice(from, to));

/** The index after the bracket that closes the one at `open`, or past the end of `text` when none does. */
function afterClose(text, open) {
  let depth = 0;
  let quote = "";
  for (let at = open; at < text.length; at += 1) {
    const char = text[at];
    if (char === "\\") at += 1;
    else if (quote) {
      if (char === quote) quote = "";
    } else if (char === '"' || char === "'") quote = char;
    else if (char === "(" || char === "[") depth += 1;
    else if ((char === ")" || char === "]") && --depth === 0) return at + 1;
  }
  return text.length + 1;
}

/** Where the subject compound of the complex selector `selector` starts: after its last combinator. */
function subjectStart(selector) {
  const cuts = topLevelCuts(selector, " \t\n\r\f>+~");
  return cuts[cuts.length - 1][0];
}

const NAME = /^(?:[-\w]|[\u0080-\uffff]|\\.)+/;

/**
 * The simple selectors of `compound`, in order: `kind` is "key" for one an engine can file a rule under (id, class,
 * attribute, tag), "list" for an `:is()` or `:where()`, "element" for a pseudo-element, "parent" for `&`, else
 * "other". Undefined for text this does not read as a compound.
 */
function simpleSelectors(compound) {
  const parts = [];
  let at = 0;
  while (at < compound.length) {
    const char = compound[at];
    let end;
    let kind = "other";
    let name;
    if (char === "[") {
      end = afterClose(compound, at);
      // Nearly every element has a class, so a test of its text is no key.
      kind = /^\[\s*class\b/i.test(compound.slice(at)) ? "other" : "key";
    } else if (char === "." || char === "#") {
      const match = NAME.exec(compound.slice(at + 1));
      if (!match) return undefined;
      end = at + 1 + match[0].length;
      kind = "key";
    } else if (char === ":") {
      const colons = compound[at + 1] === ":" ? 2 : 1;
      const match = NAME.exec(compound.slice(at + colons));
      if (!match) return undefined;
      name = match[0].toLowerCase();
      end = at + colons + match[0].length;
      if (compound[end] === "(") end = afterClose(compound, end);
      // The four pseudo-elements that one colon may name.
      const element = colons === 2 || ["before", "after", "first-line", "first-letter"].includes(name);
      kind = element ? "element" : name === "is" || name === "where" ? "list" : "other";
    } else if (char === "&") {
      end = at + 1;
      kind = "parent";
    } else if (char === "*") {
      end = at + 1;
    } else {
      // A tag, with its namespace when it has one.
      const match = /^(?:[-\w|]|[\u0080-\uffff]|\\.)+/.exec(compound.slice(at));
      if (!match) return undefined;
      end = at + match[0].length;
      kind = match[0].endsWith("*") ? "other" : "key";
    }
    if (end > compound.length) return undefined;
    parts.push({ kind, name, text: compound.slice(at, end) });
    at = end;
  }
  return parts;
}

/** True when the subject compound of the complex selector `selector` has a key. */
function subjectHasKey(selector) {
  const text = selector.trim();
  const parts = simpleSelectors(text.slice(subjectStart(text)));
  return parts !== undefined && parts.some((part) => part.kind === "key");
}

/**
 * The selectors to write for the complex selector `selector` when its subject is only a list, or undefined to
 * leave it as it is.
 */
export function keyedListSubject(selector) {
  if (!selector.includes(":is(") && !selector.includes(":where(")) return undefined;
  const text = selector.trim();
  const start = subjectStart(text);
  const parts = simpleSelectors(text.slice(start));
  if (!parts || parts.some((part) => part.kind === "key" || part.kind === "parent")) return undefined;
  const index = parts.findIndex((part) => part.kind === "list" || part.kind === "element");
  const list = parts[index];
  if (!list || list.kind !== "list" || !list.text.endsWith(")")) return undefined;
  const open = list.text.indexOf("(");
  const args = splitTopLevel(list.text.slice(open + 1, -1), ",").map((arg) => arg.trim());
  // An argument with a nesting `&` is left alone: lowered, it names the parent, and outside the list it would
  // name it a second time.
  if (args.length < 2 || !args.every((arg) => arg !== "" && !arg.includes("&") && subjectHasKey(arg))) return undefined;
  const before =
    text.slice(0, start) +
    parts
      .slice(0, index)
      .map((part) => part.text)
      .join("");
  const after = parts
    .slice(index + 1)
    .map((part) => part.text)
    .join("");
  // `:where(a, b)` has no specificity to keep, so its argument alone is the selector.
  const kept = list.name === "where" ? "" : list.text;
  return [...new Set(args)].map((arg) => `${before}:where(${arg})${kept}${after}`);
}

/** The selector list of `rule` with each list subject keyed, or undefined when none changes. */
export function keyedSelectors(rule) {
  if (!rule.selector.includes(":is(") && !rule.selector.includes(":where(")) return undefined;
  // A keyframe's `from` or `50%` is no selector.
  if (rule.parent?.type === "atrule" && /keyframes$/i.test(rule.parent.name)) return undefined;
  // A rule with a rule nested in it is left alone: lowered, its selector list is wrapped in one `:is(...)`
  // for the child, which is a list subject again.
  if (rule.some((node) => node.type === "rule")) return undefined;
  let changed = false;
  const out = rule.selectors.flatMap((selector) => {
    const keyed = keyedListSubject(selector);
    if (!keyed) return [selector];
    changed = true;
    return keyed;
  });
  return changed ? out : undefined;
}

export default function keyListSubjects() {
  return {
    postcssPlugin: "cmux-key-list-subjects",
    // After the focus-ring gate's Rule pass, which writes selectors too, and before the `:has` split
    // (postcss.config.mjs): a keyed list that holds a `:has(` is then written one rule per selector.
    OnceExit(root) {
      root.walkRules((rule) => {
        const selectors = keyedSelectors(rule);
        if (selectors) rule.selectors = selectors;
      });
    },
  };
}
keyListSubjects.postcss = true;
