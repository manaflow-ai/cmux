// One spelling per agent-pane part. A selector that a `*Selectors.ts` module under src/ exports
// (transcriptSelectors.ts, session-info/sessionInfoSelectors.ts, ...) is that part's only source:
// tests and galleries import the constant. Typed raw, a part's lookup drifts into many spellings, and
// a change to what the part is (Jump up carrying Jump to latest's class, #40454) means rewriting
// every file that typed it. This refuses the raw string in webviews/test and in src/**/*.gallery.* or
// *.test.* files, attribute quoting aside, and names the constant to import.
//
// A lookup inside a function Playwright runs in the page (page.evaluate, waitForFunction,
// addInitScript) cannot see an import: pass the constant in as the function's argument.
import { readdirSync, readFileSync } from "node:fs";
import { dirname, join, relative, sep } from "node:path";
import { fileURLToPath } from "node:url";
import { lineNumberAt, parseOxc, stringLikeText, walkOxc, type OxcNode } from "./oxcAst";

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");

function walk(dir: string): string[] {
  return readdirSync(dir, { withFileTypes: true }).flatMap((entry) => {
    const full = join(dir, entry.name);
    if (entry.isDirectory()) return entry.name === "node_modules" ? [] : walk(full);
    return /\.(ts|tsx)$/.test(entry.name) ? [full] : [];
  });
}

/** `[a='b']`, `[a="b"]` and `[a=b]` are one selector; so are `a>b` and `a > b`. */
export function normalizeSelector(selector: string): string {
  return selector
    .trim()
    .replace(/\[([\w-]+)=(["']?)([^\]"']*)\2\]/g, '[$1="$3"]')
    .replace(/\s*([>+~])\s*/g, " $1 ")
    .replace(/\s+/g, " ");
}

export interface OwnedSelector {
  name: string;
  module: string;
  value: string;
}

export async function ownedSelectors(root = ROOT): Promise<Map<string, OwnedSelector>> {
  const owned = new Map<string, OwnedSelector>();
  for (const file of walk(join(root, "src")).filter((f) => f.endsWith("Selectors.ts"))) {
    const exports = (await import(file)) as Record<string, unknown>;
    for (const [name, value] of Object.entries(exports)) {
      if (typeof value !== "string") continue;
      const key = normalizeSelector(value);
      const prior = owned.get(key);
      if (prior) throw new Error(`${value} is exported twice: ${prior.module} ${prior.name} and ${file} ${name}`);
      owned.set(key, { name, module: file, value });
    }
  }
  return owned;
}

export function checkedFiles(root = ROOT): string[] {
  return [
    ...walk(join(root, "test")),
    ...walk(join(root, "src")).filter((f) => /\.(gallery|test)\.tsx?$/.test(f)),
  ].filter((f) => !f.endsWith("Selectors.ts"));
}

export interface RawSelector {
  file: string;
  line: number;
  start: number;
  end: number;
  owner: OwnedSelector;
}

const ASCII_CHAR_ESCAPE =
  /\\(?:u(?:00[0-7][0-9a-fA-F]|\{0*[0-7]?[0-9a-fA-F]\})|x[0-7][0-9a-fA-F]|0?[1-7][0-7]|1[0-7][0-7]|\r?\n)/;

function escapeRegex(value: string): string {
  return value.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

/**
 * Sound raw-source pattern for a normalized selector `key`: matches every raw JS/TS string or
 * template body (without character/line-continuation escapes) that `normalizeSelector()` can turn
 * into `key`. Accounts for optional/escaped quotes in `[k="v"]` (`[k=v]`, `[k='v']`, `[k=\"v\"]`),
 * flexible spacing around combinators (`>`, `+`, `~`), and collapsed whitespace. Strictly linear
 * (no nested quantifiers).
 */
function selectorRawPattern(key: string): string {
  let out = "";
  let i = 0;
  while (i < key.length) {
    // Normalized combinator: " > ", " + ", " ~ " -> \s*[>+~]\s*
    if (
      key[i] === " " &&
      i + 2 < key.length &&
      (key[i + 1] === ">" || key[i + 1] === "+" || key[i + 1] === "~") &&
      key[i + 2] === " "
    ) {
      out += `(?:\\s|\\\\[tnrfv])*${escapeRegex(key[i + 1]!)}(?:\\s|\\\\[tnrfv])*`;
      i += 3;
      continue;
    }
    // Normalized attribute selector: [name="value"] -> \[name=\\?["']?<value>\\?["']?\]
    if (key[i] === "[") {
      const attrMatch = /^\[([\w-]+)="([^\]"]*)"\]/.exec(key.slice(i));
      if (attrMatch) {
        const attrName = escapeRegex(attrMatch[1]!);
        const attrValue = selectorRawPattern(attrMatch[2]!);
        out += `\\[${attrName}=\\\\?["']?${attrValue}\\\\?["']?\\]`;
        i += attrMatch[0].length;
        continue;
      }
    }
    if (key[i] === " ") {
      out += "(?:\\s|\\\\[tnrfv])+";
      i += 1;
      continue;
    }
    out += escapeRegex(key[i]!);
    i += 1;
  }
  return out;
}

function buildSelectorHint(owned: Map<string, OwnedSelector>): RegExp | null {
  if (owned.size === 0) return null;
  const patterns: string[] = [];
  for (const key of owned.keys()) {
    if (!key) return null;
    patterns.push(selectorRawPattern(key));
  }
  return new RegExp(`(?:${patterns.join("|")})|${ASCII_CHAR_ESCAPE.source}`);
}

function rawSelectorsWithHint(
  file: string,
  text: string,
  owned: Map<string, OwnedSelector>,
  hint: RegExp | null,
): RawSelector[] {
  if (owned.size === 0) return [];
  if (hint !== null && !hint.test(text)) return [];
  const source = parseOxc(file, text, "tsx");
  const found: RawSelector[] = [];
  walkOxc(source.program as unknown as OxcNode, (node) => {
    const literal = stringLikeText(node);
    if (literal !== undefined) {
      const owner = owned.get(normalizeSelector(literal));
      if (owner) {
        const start = node.start;
        found.push({ file, line: lineNumberAt(source, start), start, end: node.end, owner });
      }
    }
  });
  return found;
}

export function rawSelectors(file: string, text: string, owned: Map<string, OwnedSelector>): RawSelector[] {
  return rawSelectorsWithHint(file, text, owned, buildSelectorHint(owned));
}

export function importPath(fromFile: string, module: string): string {
  const path = relative(dirname(fromFile), module).replace(/\.ts$/, "").split(sep).join("/");
  return path.startsWith(".") ? path : `./${path}`;
}

if (import.meta.main) {
  const owned = await ownedSelectors();
  const hint = buildSelectorHint(owned);
  const found = checkedFiles().flatMap((file) => rawSelectorsWithHint(file, readFileSync(file, "utf8"), owned, hint));
  for (const raw of found) {
    console.error(
      `${relative(ROOT, raw.file)}:${raw.line}: ${JSON.stringify(raw.owner.value)} is ${raw.owner.name}; ` +
        `import { ${raw.owner.name} } from "${importPath(raw.file, raw.owner.module)}" (inside a page function, pass it in as an argument)`,
    );
  }
  if (found.length > 0) {
    console.error(`check-pane-selectors: ${found.length} raw agent-pane selector(s); import the constant instead.`);
    process.exit(1);
  }
  console.log(`check-pane-selectors: ${owned.size} owned selectors, none typed raw in tests or galleries.`);
}
