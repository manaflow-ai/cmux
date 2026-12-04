// Selectors that make Chromium restyle whole subtrees (Leo, 2026-11-11, ask-17cca003dd: "It's still okay,
// if only it's fast. But it's not fast. It doesn't move at 120 hertz. That's our problem."). A send from
// the latest row restyled the whole pane several times in its first frames (bench/send-motion-frames.bench.ts:
// style 340 ms and layout 178 ms of an 840 ms window at 4x CPU, before), from three kinds of rule:
// - a `:has()` rule whose subject after it is a bare tag or any element (`X:has(Y) > :last-child`,
//   `X:has(Y) button`): Chromium keeps one restyle list for every `:has()` rule in the page, so each
//   `:has()` change anywhere restyled every such element, or the element's whole subtree;
// - a sibling rule (`+`, `~`) whose subject is any element (`* + *`, `:not(.a) ~ :not(.a)`): every row
//   inserted restyled the whole thread;
// - a rule on an ancestor's `style` attribute (`.ol[style*=...] > li`): every inline style write (the send
//   motion's, the follow glide's, each frame) restyled the elements it names under the written element.
// - a sibling rule with, on its left, an `:is()` or `:where()` that has a branch naming no class, id,
//   attribute or tag (`:is(:hover, :focus-visible)`, or the focus-ring gate `:where(:not(:root[...] *))`
//   after a `:focus-visible` there): Chromium then treats that part as any element, so every node a
//   streaming reply inserted restyled its later siblings and searched their subtrees (2026-11-17:
//   25-40% of the chat page's style time while a reply streamed). Write one selector per state.
// - a `:has()` on the transcript's scroller, thread or an ancestor of them that looks at its whole subtree
//   (`.acpmux-scroll:has(.acpmux-row[...]) X`): Chromium checks it again for every node a streamed chunk
//   inserts, and each check restyled the mounted rows (Leo, 2026-11-22: "the interactive/visible parts of cmux
//   are not prioritized enough": 5,900 elements in one recalc while a reply streamed, composer-typing.bench.ts
//   --trace). The component sets an attribute instead (`data-live-line`, `data-asks`); `:has(> X)` is fine.
// Each subject names a class, an id or an attribute instead (or `:nth-child(of)` / `:not(:first-child)`).
// The selectors checked are the built ones: after the focus-ring gate (scripts/postcss/focusRingGate.mjs).
import { expect, test } from "bun:test";
import fs from "node:fs";
import path from "node:path";
import { gateFocusVisible } from "../scripts/postcss/focusRingGate.mjs";

const src = path.resolve(import.meta.dir, "../src");

/// Pages outside the agent pane's document whose broad subject costs a handful of elements, with why.
const ALLOWED = new Map<string, string>([
  // The Markdown viewer's diagram fallback: one `pre` per diagram, in its own page.
  ['pages/markdown/styles.css .md-code-diagram:has(.md-diagram[data-state="error"]) pre', "one pre per diagram"],
  // Home's stage beside an open sheet: the stage's children are components with no shared class yet.
  // Follow-up: key them on a stage attribute the page sets when a sheet is open.
  ["pages/home-channels/ledger.css .lg-stage:has(> .lg-sheet) > :not(.lg-sheet)", "Home page, stage children"],
  [
    "pages/home-channels/chiefWork.css .lg-stage:has(> .hc-chief-work-scope) > :not(.hc-chief-work-scope)",
    "Home page, stage children",
  ],
]);

function cssFiles(dir: string): string[] {
  return fs.readdirSync(dir, { withFileTypes: true }).flatMap((entry) => {
    const full = path.join(dir, entry.name);
    if (entry.isDirectory()) return entry.name === "node_modules" ? [] : cssFiles(full);
    return entry.name.endsWith(".css") ? [full] : [];
  });
}

/// Every rule's selector text (at-rule preludes skipped), comments removed.
function selectorTexts(css: string): string[] {
  const text = css.replace(/\/\*[\s\S]*?\*\//g, "");
  const out: string[] = [];
  let buffer = "";
  for (const ch of text) {
    if (ch === "{") {
      const prelude = buffer.trim();
      if (prelude && !prelude.startsWith("@")) out.push(prelude);
      buffer = "";
    } else if (ch === "}" || ch === ";") buffer = "";
    else buffer += ch;
  }
  return out;
}

/// Splits at `separator` outside parentheses and brackets.
function splitTop(text: string, separator: (ch: string) => boolean): string[] {
  const parts: string[] = [];
  let depth = 0;
  let current = "";
  for (const ch of text) {
    if (ch === "(" || ch === "[") depth++;
    if (ch === ")" || ch === "]") depth--;
    if (depth === 0 && separator(ch)) {
      parts.push(current);
      current = "";
    } else current += ch;
  }
  parts.push(current);
  return parts.map((part) => part.trim()).filter(Boolean);
}

/// The selector's compounds and the combinators between them (" ", ">", "+", "~").
function compounds(selector: string): { parts: string[]; combinators: string[] } {
  // A selector split over lines (the formatter breaks long ones) is the same selector on one line.
  const spaced = selector.replace(/\s+/g, " ").replace(/\s*([>+~])\s*/g, " $1 ");
  const tokens = splitTop(spaced, (ch) => ch === " ");
  const parts: string[] = [];
  const combinators: string[] = [];
  let pending = " ";
  for (const token of tokens) {
    if (token === ">" || token === "+" || token === "~") pending = token;
    else {
      if (parts.length) combinators.push(pending);
      parts.push(token);
      pending = " ";
    }
  }
  return { parts, combinators };
}

/// What a compound keeps once functional pseudo-classes' arguments are dropped (`:not(.a)` names nothing).
const ownPart = (compound: string) => compound.replace(/\((?:[^()]|\([^()]*\))*\)/g, "()");
/// It names a class, an id or an attribute of its own, or is an `:is()`/`:where()` every branch of which does.
const named = (compound: string): boolean => {
  if (/[.#[]/.test(ownPart(compound))) return true;
  const list = /:(?:is|where)\(((?:[^()]|\([^()]*\))*)\)/.exec(compound)?.[1];
  return !!list && splitTop(list, (ch) => ch === ",").every((branch) => named(compounds(branch).parts.at(-1) ?? ""));
};
/// It names nothing at all: any element (`*`, `:last-child`, `:not(.a)`).
const anyElement = (compound: string) => !named(compound) && !/^[a-z]/i.test(ownPart(compound));

/// The argument of each `:is(...)` and `:where(...)` in `compound`, nested ones too.
function listArguments(compound: string): string[] {
  const out: string[] = [];
  for (const match of compound.matchAll(/:(?:is|where|matches|-webkit-any)\(/g)) {
    let depth = 1;
    let end = match.index! + match[0].length;
    for (; end < compound.length && depth; end++) {
      if (compound[end] === "(") depth++;
      else if (compound[end] === ")") depth--;
    }
    out.push(compound.slice(match.index! + match[0].length, end - 1));
  }
  return out;
}
/// It holds an `:is()` or `:where()` with a branch that names no class, id or attribute (a tag is no
/// feature for Blink's sibling invalidation either).
const namelessList = (compound: string): boolean =>
  listArguments(compound).some((list) =>
    splitTop(list, (ch) => ch === ",").some((branch) => {
      return !named(compounds(branch).parts.at(-1) ?? "");
    }),
  );

/// The transcript's scroller and thread and the pane boxes above them: every streamed node lands under these.
const TRANSCRIPT_ANCESTOR = /\.acpmux-(?:scroll|thread|stage|main|pane)(?![\w-])/;

/// A compound's `:has()` arguments that reach into the whole subtree (not `> X`, `+ X` or `~ X`).
const subtreeHas = (compound: string) =>
  [...compound.matchAll(/:has\(((?:[^()]|\((?:[^()]|\([^()]*\))*\))*)\)/g)].some(([, argument]) =>
    splitTop(argument!, (ch) => ch === ",").some((branch) => !/^[>+~]/.test(branch.trim())),
  );

function findings(file: string, selector: string): string[] {
  const out: string[] = [];
  const all = compounds(selector).parts;
  if (all.some((part) => TRANSCRIPT_ANCESTOR.test(ownPart(part)) && subtreeHas(part)))
    out.push("a :has() on a transcript ancestor that looks at its whole subtree");
  const { parts, combinators } = compounds(selector);
  const subject = parts.at(-1);
  if (!subject || parts.length < 2) return out.filter(() => !ALLOWED.has(`${file} ${selector}`));
  if (parts.slice(0, -1).some((part) => /\[\s*style\b/.test(part))) out.push("a rule on an ancestor's style attribute");
  const hasAt = parts.findIndex((part) => part.includes(":has("));
  if (hasAt >= 0 && hasAt < parts.length - 1 && !named(subject))
    out.push(`a :has() rule whose subject (${subject}) names no class, id or attribute`);
  if (combinators.some((combinator) => combinator === "+" || combinator === "~") && anyElement(subject))
    out.push(`a sibling rule whose subject (${subject}) is any element`);
  // Only a compound right before a `+` or `~`: Blink drops sibling features at a descendant combinator.
  if (parts.some((part, index) => (combinators[index] === "+" || combinators[index] === "~") && namelessList(part)))
    out.push("a sibling rule with an :is() or :where() of states on its left");
  return out.filter(() => !ALLOWED.has(`${file} ${selector.replace(/\s+/g, " ")}`));
}

test("no selector restyles a whole subtree on a :has(), sibling or inline-style change", () => {
  const found: string[] = [];
  for (const full of cssFiles(src)) {
    const file = path.relative(src, full);
    for (const group of selectorTexts(fs.readFileSync(full, "utf8")))
      for (const selector of splitTop(gateFocusVisible(group), (ch) => ch === ","))
        for (const finding of findings(file, selector)) found.push(`${file}: ${selector} (${finding})`);
  }
  expect(found).toEqual([]);
});

test("the detector catches each kind", () => {
  expect(findings("x.css", ".a:has(.b) > :last-child")).toHaveLength(1);
  expect(findings("x.css", ".a:has(.b) button")).toHaveLength(1);
  // Split over lines, as the formatter writes a long one (the Stop bump's rule hid this way).
  expect(findings("x.css", ".a\n  .b:has(> .c)\n  > :not(.c)")).toHaveLength(1);
  expect(findings("x.css", ".md > * + *")).toHaveLength(1);
  expect(findings("x.css", ".c > :not(.d) ~ :not(.d)")).toHaveLength(1);
  expect(findings("x.css", '.ol[style*="--x"] > li')).toHaveLength(1);
  expect(findings("x.css", ".a:has(.b) > svg[data-icon]")).toEqual([]);
  expect(findings("x.css", ".md > :not(:first-child)")).toEqual([]);
  expect(findings("x.css", ".c > :nth-child(n + 2 of :not(.d))")).toEqual([]);
  expect(findings("x.css", ".a:has(.b)")).toEqual([]);
  expect(findings("x.css", '.icon[style*="background-image"]')).toEqual([]);
  expect(findings("x.css", ".tag > .x ~ svg[data-icon]")).toEqual([]);
  expect(findings("x.css", '.tag:where(:not(:root[data-m="p"] *)) ~ svg[data-icon]')).toHaveLength(1);
  expect(findings("x.css", ".tag.is-open:is(:hover, :focus-visible) ~ svg[data-icon]")).toHaveLength(1);
  expect(findings("x.css", ".tag.is-open:is(:hover) + .x")).toHaveLength(1);
  expect(findings("x.css", '.tag ~ svg[data-icon]:where(:not(:root[data-m="p"] *))')).toEqual([]);
  expect(findings("x.css", ".tag.is-open:hover ~ svg[data-icon]")).toEqual([]);
  expect(findings("x.css", '.goal:is([data-look="head"], [data-look="foot"]) + .x')).toEqual([]);
  expect(findings("x.css", '.goal:is([data-look="head"], li) + .x')).toHaveLength(1);
  expect(findings("x.css", ".a:is(:hover) .b + .c")).toEqual([]);
  expect(findings("x.css", ".a:not(.b) + .d")).toEqual([]);
  expect(findings("x.css", ":root:not([data-a], [data-b]) .x + .d")).toEqual([]);
});

// Wide `:has()` whose subject is a whole part (the composer form, its card, the dock, `body`) and whose
// argument is focus or a descendant: Chromium checked it again for every node a keystroke or a streamed
// chunk inserted under the part (transcript-motion-model step 7, invariant I8). The part's owner writes
// the state as an attribute instead: `data-focused` (ComposerBox, Composer, App's dock, NewTabScreen),
// `data-queue` (ComposerQueue), `data-strip` (Composer's location strip), `data-foot` (the forms, App's
// dock). These forms may not come back in the agent pane's CSS.
const WIDE_HAS: [RegExp, string][] = [
  [/:has\(\s*>\s*\.acpmux-composer-box\s+:focus-visible/, "the form's card focus: [data-focused]"],
  [/\.acpmux-composer-box:has\(\s*:focus-visible/, "the card's focus: [data-focused]"],
  [/\.nt-box:has\(\s*:focus-visible/, "the New Tab box's focus: [data-focused]"],
  [/\.nt-composer:has\([^)]*:focus-visible/, "the New Tab composer's focus: [data-focused]"],
  [/\bbody:has\(/, "a body-wide :has(): the owner's class or attribute"],
  [/\.acpmux-dock:has\(/, "the dock's focus or foot: [data-focused] / [data-foot]"],
  [/:has\(\s*>\s*\.acpmux-composer-queue\s*\)/, "the form's queue: [data-queue]"],
  [/:has\(\s*>\s*\.acpmux-composer-strip\s*\)/, "the form's strip: [data-strip]"],
  [/:has\(\s*\.acpmux-composer-foot\b/, "the form's foot: [data-foot]"],
];

function wideHas(css: string): string[] {
  const out: string[] = [];
  for (const group of selectorTexts(css))
    for (const selector of splitTop(group, (ch) => ch === ","))
      for (const [pattern, instead] of WIDE_HAS) if (pattern.test(selector)) out.push(`${selector} (${instead})`);
  return out;
}

test("the composer and dock read owner-set attributes, not a wide :has()", () => {
  const found: string[] = [];
  for (const full of cssFiles(path.join(src, "agent-session")))
    for (const hit of wideHas(fs.readFileSync(full, "utf8"))) found.push(`${path.relative(src, full)}: ${hit}`);
  expect(found).toEqual([]);
});

test("the wide :has() ban catches each replaced form", () => {
  for (const css of [
    ".acpmux-composer:has(> .acpmux-composer-box :focus-visible) { color: red }",
    ".acpmux-composer-box:has(:focus-visible) { color: red }",
    ".nt-box:has(:focus-visible) { color: red }",
    "body:has(.nt-popover-open) .nt-popover { color: red }",
    ".acpmux-dock:has(:focus-visible) { color: red }",
    ".acpmux-composer:has(.acpmux-composer-foot) .x { color: red }",
    ".acpmux-composer:has(> .acpmux-composer-queue) .x { color: red }",
    ".acpmux-composer:not(:has(> .acpmux-composer-strip)) { color: red }",
  ])
    expect(wideHas(css)).toHaveLength(1);
  expect(wideHas(".acpmux-composer[data-queue] .x { color: red }")).toEqual([]);
  expect(wideHas("/* .acpmux-dock:has(x) */ .a { color: red }")).toEqual([]);
  expect(wideHas(".acpmux-queue-row:has(+ .acpmux-queue-row) { color: red }")).toEqual([]);
  // A mixed argument (any of several children) still needs `:has()`; the strip on New Tab is not streamed.
  expect(
    wideHas(".a + .acpmux-composer:not(:has(> .acpmux-composer-queue, > .acpmux-composer-strip)) { color: red }"),
  ).toEqual([]);
  expect(wideHas(".nt-composer:has(.acpmux-composer-strip) .nt-box { color: red }")).toEqual([]);
});

// Size containers over the transcript (Leo, 2026-11-29, ask c-1105ee4cc6: "we don't fucking adjust fast like
// Claude Code does when the, you know, the pane is resized"). WebKit re-resolves a size container's whole
// subtree whenever its width changes, so `.acpmux-scroll{container-type:inline-size}` restyled every mounted
// row on each step of a pane drag: 23 ms a step at 2000 turns, 2 ms without (bench/pane-resize-drag.bench.ts
// with DRAG_BENCH_PROBE, the detector; its `containers` line lists every size container on the page). A
// block that needs its own width (cv-fit, MessageGroupHead, TurnWaterfall) declares a container on itself.
const TRANSCRIPT_ANCESTORS = ["acpmux-stage", "acpmux-scroll", "acpmux-thread", "acpmux-main", "acpmux-shell"];

function sizeContainersOver(css: string): string[] {
  const text = css.replace(/\/\*[\s\S]*?\*\//g, "");
  const out: string[] = [];
  for (const match of text.matchAll(/([^{}]+)\{([^{}]*)\}/g)) {
    const [, prelude, body] = match;
    if (!/(^|[;\s])container(-type)?\s*:\s*(?!normal)[^;]*(inline-size|size)/.test(body)) continue;
    for (const selector of splitTop(prelude.trim(), (ch) => ch === ",")) {
      const last = compounds(selector.trim()).parts.at(-1) ?? "";
      const classes = [...ownPart(last).matchAll(/\.([\w-]+)/g)].map((m) => m[1]);
      if (classes.some((c) => TRANSCRIPT_ANCESTORS.includes(c))) out.push(selector.trim());
    }
  }
  return out;
}

test("no transcript ancestor is a size container", () => {
  const found = cssFiles(path.join(src, "agent-session")).flatMap((file) =>
    sizeContainersOver(fs.readFileSync(file, "utf8")).map((s) => `${path.relative(src, file)} ${s}`),
  );
  expect(found).toEqual([]);
});

test("the size-container detector catches each form", () => {
  expect(sizeContainersOver(".acpmux-scroll{color:red;container-type:inline-size}")).toEqual([".acpmux-scroll"]);
  expect(sizeContainersOver(".acpmux-main > .acpmux-stage{container:stage/inline-size}")).toEqual([
    ".acpmux-main > .acpmux-stage",
  ]);
  expect(sizeContainersOver(".acpmux-stage[data-x]{container-type:size}")).toEqual([".acpmux-stage[data-x]"]);
  expect(sizeContainersOver(".acpmux-scroll{container-type:normal}")).toEqual([]);
  expect(sizeContainersOver(".acpmux-scroll .cv-fit{container-type:inline-size}")).toEqual([]);
  expect(findings("x.css", '.acpmux-scroll:has(.acpmux-row[data-row-id="x"]) .acpmux-row')).toHaveLength(1);
  expect(findings("x.css", ".acpmux-main:has(.acpmux-asks-stack)")).toHaveLength(1);
  expect(findings("x.css", ".acpmux-scroll:has(> .acpmux-find)")).toEqual([]);
  expect(findings("x.css", ".acpmux-stage:has(>.acpmux-scroll>.acpmux-find)>.acpmux-summary-card")).toEqual([]);
  expect(findings("x.css", ".acpmux-dock:has(.acpmux-composer-foot)")).toEqual([]);
});
