#!/usr/bin/env node
// Fails when shipped web UI shows English that no string catalog translates.
//
//   node scripts/cmux-next/check-web-literals.mjs [--root REPO] [--list]
//   (webviews: `bun run check:web-literals`)
//
// Why it exists (2026-12-07): in a Japanese or Chinese app, Settings' sidebar groups, section titles and the Local
// storage row, the Files page, the immersive onboarding and the Chief inspector stayed English. None of them was
// missing a translation in a catalog; they never reached one. Each was an English literal in a .tsx component or
// a JSON layout (webviews/src/pages/settings/phase1Layout.json, `key: null`), and no check looked at web sources:
// scripts/cmux-next/check-l10n.sh and localization_catalog.py only read catalogs, and gen-strings.mjs only fails on
// a key a catalog already has.
//
// What it reads: every source file the shipped pages bundle (the pages build-pages-web.sh lists, the agent pane, the
// agent activity strip, the guest page and Chief web), found the way the bundler finds them (esbuild's metafile), so a
// component is checked exactly when it can ship. Tests, galleries, experiments (`*.experiment.ts`: the gallery's
// arms, a developer tool), mocks and fixtures are not part of the app's UI and are skipped by name.
//
// What fails, in those files:
//   1. JSX text with a word in it (`<div>Local storage</div>`).
//   2. A user-facing attribute given a literal (`placeholder`, `title`, `aria-label`, `alt`, `label`, ...).
//   3. Any other string literal that reads as English prose: two or more words starting with a capital
//      ("Manage archived workspaces, worktree cleanup and build caches."), or one word ending in an ellipsis.
//   4. A Settings layout string (phase1Layout.json: sidebar group, section title, row title or summary) whose
//      derived catalog key (phase1Overhaul.ts) is missing, has English that differs from the JSON, or misses a locale.
//
// What passes:
//   - Text read through a catalog (`t("key")`, `translate`, `useT()`, a page's `strings.t`).
//   - Product, brand, model and harness names, and technical tokens, listed in scripts/l10n-allowlist.json: a literal
//     made only of those (and punctuation, digits, spaces) is not a missing translation. Names are never translated.
//   - English that is only the fallback of a catalog key beside it (`{ title: "Idle Workspaces", key: "settings.x" }`,
//     drawn by `text({ text, key })`), when that key has this English and every language.
//   - A literal that is not interface text (a prompt sent to an agent, a log line, a shell command), marked on its line
//     or the line before with `l10n-exempt: <why>` (or the older `l10n-allow: <why>`); the reason is required. A
//     comment block with it right above a declaration, function or JSX `{...}` exempts that whole construct.
//   - A file whose literals are all such text, listed with its reason in scripts/l10n-allowlist.json `files`
//     (its `// l10n-allow-file:` header alone no longer exempts it: those markers had hidden real UI copy).
import fs from "node:fs";
import path from "node:path";
import { createRequire } from "node:module";
import { fileURLToPath, pathToFileURL } from "node:url";

const argv = process.argv.slice(2);
const flag = (name) => argv.includes(name);
const option = (name) => {
  const at = argv.indexOf(name);
  return at >= 0 ? argv[at + 1] : undefined;
};
const repo = path.resolve(option("--root") ?? path.join(path.dirname(fileURLToPath(import.meta.url)), "../.."));
const webviews = path.join(repo, "webviews");
const require = createRequire(path.join(webviews, "package.json"));
const ts = require("typescript");
const { build } = require("esbuild");

const LOCALES = ["en", "ar", "bs", "da", "de", "es", "fr", "it", "ja", "km", "ko", "nb", "pl", "pt-BR", "ru", "th", "tr", "uk", "vi", "zh-Hans", "zh-Hant"];
const allowlist = JSON.parse(fs.readFileSync(path.join(repo, "scripts/l10n-allowlist.json"), "utf8"));

// ---- the shipped source files -------------------------------------------------------------------------------
function shippedEntries() {
  const sh = fs.readFileSync(path.join(repo, "scripts/cmux-next/build-pages-web.sh"), "utf8");
  const pages = new Set(
    [...sh.matchAll(/PAGES="([^"]*)"/g)].flatMap((m) => m[1].split(/\s+/)).filter((p) => p && !p.startsWith("$")),
  );
  const src = path.join(webviews, "src");
  const entries = [...pages].map((p) => path.join(src, "pages", p, "main.tsx")).filter((f) => fs.existsSync(f));
  for (const extra of ["agent-session/acpmux/main.tsx", "agent-activity/main.tsx", "agent-session/guest/main.tsx", "chief-web/main.tsx"]) {
    const file = path.join(src, extra);
    if (fs.existsSync(file)) entries.push(file);
  }
  return entries;
}

const SKIPPED_NAME = /\.(test|spec|gallery|experiment|bench|stories)\.[cm]?[jt]sx?$|\.d\.ts$|(^|\/)(mock|Mock)[^/]*\.[jt]sx?$|[Ff]ixtures?[^/]*\.[jt]sx?$|\/fixtures\/|\/generated\//;

async function shippedFiles() {
  const result = await build({
    entryPoints: shippedEntries(),
    absWorkingDir: webviews,
    bundle: true,
    write: false,
    metafile: true,
    splitting: true,
    format: "esm",
    outdir: path.join(webviews, ".l10n-check-out"),
    logLevel: "silent",
    loader: Object.fromEntries(
      [".css", ".png", ".jpg", ".gif", ".webp", ".woff", ".woff2", ".ttf", ".wasm", ".mp3", ".mp4"].map((ext) => [ext, "empty"]).concat(
        [".svg", ".md", ".txt", ".html"].map((ext) => [ext, "text"]),
      ),
    ),
    plugins: [
      {
        name: "outside",
        setup(b) {
          // Query imports (`?raw`, `?worker`) and virtual modules are build plugins' inputs, not sources.
          b.onResolve({ filter: /\?|^virtual:/ }, (a) => ({ path: a.path, external: true }));
        },
      },
    ],
  });
  return Object.keys(result.metafile.inputs)
    .filter((f) => f.startsWith("src/") && /\.(tsx?|mts)$/.test(f) && !SKIPPED_NAME.test(f))
    .sort();
}

// ---- what counts as English that needs a catalog --------------------------------------------------------------
const NAMES = [...allowlist.brandNames, ...allowlist.technical].sort((a, b) => b.length - a.length);
const escaped = NAMES.map((n) => n.replace(/[.*+?^${}()|[\]\\]/g, "\\$&"));
const NAME_RE = new RegExp(`(?<![A-Za-z])(?:${[...(allowlist.patterns ?? []), ...escaped].join("|")})(?![A-Za-z])`, "g");
/** The literal with every allowlisted name taken out: what a person would read as words. */
const wordsLeft = (text) => text.replace(NAME_RE, " ").replace(/\{[^}]*\}|%(\d+\$)?[@dsf]/g, " ");
const hasWord = (text) => /[A-Za-z]{2,}/.test(wordsLeft(text)) && /[a-z]/.test(wordsLeft(text));
const PROSE = /^[A-Z][a-z’']+(?:[  ]+[A-Za-z0-9’'(),:;!?…\-–—.&%$#@"“”/+]+)+$|^[A-Z][a-z]+…$/;
const KEYLIKE = /^[a-z][A-Za-z0-9_-]*(\.[A-Za-z0-9_-]+)+$/;
const isProse = (text) => {
  const trimmed = text.trim();
  return (PROSE.test(trimmed) && (trimmed.split(/\s+/).length >= 2 || trimmed.endsWith("…"))) && hasWord(trimmed);
};
const USER_ATTRS = new Set(["placeholder", "title", "aria-label", "aria-description", "aria-roledescription", "aria-valuetext", "alt", "label", "tooltip", "hint", "description", "emptyText", "heading", "summary"]);
const SKIPPED_ATTRS = /^(className|class|style|id|key|role|type|name|href|src|rel|target|lang|dir|htmlFor|form|value|defaultValue|pattern|accept|autoComplete|inputMode|enterKeyHint|d|viewBox|fill|stroke|xmlns|aria-keyshortcuts|aria-controls|aria-labelledby|aria-describedby|data-[\w-]+)$/;
const SKIPPED_CALLS = /^(t|tr|translate|translateKey|english|modeText|format|plural|console\.\w+|\w*Error|assert\w*|invariant|log\w*|warn|debug|trace|fail|describe|test|it|expect|querySelector\w*|closest|matches|matchMedia|postMessage|send|call|request|dispatch\w*|focusRoute|emit|mark|measure|fetch|addEventListener|removeEventListener|getAttribute|setAttribute|hasAttribute|startsWith|endsWith|includes|indexOf|split|replace\w*|test|exec|match\w*|has|get|delete|RegExp|Symbol|require|import)$/;

function exemptLines(text) {
  const lines = text.split("\n");
  const exempt = new Set();
  lines.forEach((line, i) => {
    // `l10n-exempt:` (this check's) and `l10n-allow:` (the older per-line marker) both need a reason.
    const m = line.match(/l10n-(?:exempt|allow):\s*(\S.*)?$/);
    if (!m) return;
    if (!m[1] || m[1].replace(/\*\/|-->|}/g, "").trim().length < 3) return; // a reason is required
    exempt.add(i + 1);
    // A comment on its own exempts the first code line after its comment block; when that line starts a
    // declaration (`const WELCOME_SHORTCUTS = [...]`), findingsIn exempts the whole declaration.
    if (!/^\s*(\/\/|\{?\/\*|\*)/.test(line)) return;
    let next = i + 1;
    while (next < lines.length && /^\s*(\/\/|\{?\/\*|\*)/.test(lines[next])) next++;
    exempt.add(next + 1);
  });
  return exempt;
}

// ---- every catalog key, for a literal that is only a keyed fallback ---------------------------------------------
let catalogTexts;
const catalogEntries = new Map();
/** A key's localizations from any .xcstrings table (or per-key .xcstrings.d file) a web page can be given. The
 *  tables are read as text once; only those that name the key are parsed (all of them are 45 MB of JSON). */
function catalogEntry(key) {
  if (catalogEntries.has(key)) return catalogEntries.get(key);
  if (!catalogTexts) {
    catalogTexts = [];
    const walk = (dir) => {
      for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
        if (entry.name === "node_modules" || entry.name.startsWith(".")) continue;
        const full = path.join(dir, entry.name);
        if (entry.isDirectory()) walk(full);
        else if (entry.name.endsWith(".xcstrings")) catalogTexts.push(fs.readFileSync(full, "utf8"));
      }
    };
    for (const dir of ["Packages/macOS/CmuxNext/Sources", "webviews/src"]) walk(path.join(repo, dir));
  }
  const quoted = JSON.stringify(key);
  let found = null;
  for (const text of catalogTexts) {
    if (!text.includes(quoted)) continue;
    const entry = JSON.parse(text).strings?.[key];
    if (entry) {
      found = entry.localizations ?? {};
      break;
    }
  }
  catalogEntries.set(key, found);
  return found;
}

/** `{ title: "Idle Workspaces", key: "settings.autoArchive.style" }`: the English is the fallback of a catalog key
 *  (`text({ text, key })`). It passes when that key exists with this English and every language; else the finding
 *  says what the key lacks. Returns null when the literal has no sibling key. */
function keyedFallback(node) {
  const property = node.parent;
  if (!ts.isPropertyAssignment(property) || property.initializer !== node || !ts.isObjectLiteralExpression(property.parent)) return null;
  const sibling = property.parent.properties.find(
    (p) => ts.isPropertyAssignment(p) && p.name.getText() === "key" && ts.isStringLiteral(p.initializer),
  );
  if (!sibling) return null;
  const key = sibling.initializer.text;
  if (!KEYLIKE.test(key)) return null; // `{ key: "⌘N", label: ... }`: a shortcut, not a catalog key
  const locs = catalogEntry(key);
  if (!locs) return `key ${key} is in no catalog`;
  const english = unitValue(locs.en);
  if (english !== node.text) return `key ${key} reads "${english}" in English, not "${node.text}"`;
  const missing = LOCALES.filter((l) => !unitValue(locs[l])?.trim());
  return missing.length ? `key ${key} has no ${missing.join(", ")}` : "";
}

/** The findings in one source file (webviews/scripts/check-web-literals.test.ts drives it). */
export function findingsIn(rel, text) {
  const out = [];
  const src = ts.createSourceFile(rel, text, ts.ScriptTarget.Latest, true, rel.endsWith(".tsx") ? ts.ScriptKind.TSX : ts.ScriptKind.TS);
  const exempt = exemptLines(text);
  const lineOf = (node) => src.getLineAndCharacterOfPosition(node.getStart(src)).line + 1;
  const report = (node, kind, value) => {
    const line = lineOf(node);
    if (exempt.has(line)) return;
    out.push({ file: rel, line, kind, text: value.replace(/\s+/g, " ").trim().slice(0, kind === "keyed fallback" ? 400 : 100) });
  };
  const visit = (node) => {
    // A declaration whose first line is exempt (a `l10n-exempt:` comment block right above it) is exempt whole.
    if ((ts.isVariableStatement(node) || ts.isPropertyAssignment(node) || ts.isFunctionDeclaration(node) || ts.isJsxExpression(node)) &&
      exempt.has(lineOf(node))) return;
    if (ts.isJsxText(node)) {
      const value = node.text.replace(/&(?:[a-z]+|#\d+|#x[0-9a-f]+);/gi, " ").trim();
      if (value && hasWord(value)) report(node, "jsx text", value);
    } else if (ts.isJsxAttribute(node) && node.initializer) {
      const name = node.name.getText(src);
      let literal;
      if (ts.isStringLiteral(node.initializer)) literal = node.initializer;
      else if (ts.isJsxExpression(node.initializer) && node.initializer.expression &&
        (ts.isStringLiteral(node.initializer.expression) || ts.isNoSubstitutionTemplateLiteral(node.initializer.expression)))
        literal = node.initializer.expression;
      if (literal && USER_ATTRS.has(name) && !KEYLIKE.test(literal.text) && hasWord(literal.text)) {
        report(literal, `${name}=`, literal.text);
        return; // reported as an attribute; not again as prose
      }
      if (SKIPPED_ATTRS.test(name)) return;
    } else if ((ts.isStringLiteral(node) || ts.isNoSubstitutionTemplateLiteral(node)) && isProse(node.text)) {
      const parent = node.parent;
      let skip =
        ts.isImportDeclaration(parent) || ts.isExportDeclaration(parent) || ts.isLiteralTypeNode(parent) ||
        ts.isCaseClause(parent) || ts.isElementAccessExpression(parent) || ts.isExternalModuleReference(parent) ||
        (ts.isPropertyAssignment(parent) && parent.name === node) ||
        (ts.isBinaryExpression(parent) && [ts.SyntaxKind.EqualsEqualsEqualsToken, ts.SyntaxKind.ExclamationEqualsEqualsToken,
          ts.SyntaxKind.EqualsEqualsToken, ts.SyntaxKind.ExclamationEqualsToken].includes(parent.operatorToken.kind));
      if (!skip && (ts.isCallExpression(parent) || ts.isNewExpression(parent))) {
        const callee = parent.expression.getText(src);
        skip = SKIPPED_CALLS.test(callee) || SKIPPED_CALLS.test(callee.split(".").pop() ?? "");
      }
      const keyed = skip ? null : keyedFallback(node);
      if (keyed === "") skip = true;
      if (!skip) report(node, keyed ? "keyed fallback" : "prose", keyed ? `${node.text} (${keyed})` : node.text);
    }
    ts.forEachChild(node, visit);
  };
  visit(src);
  return out;
}

// ---- the Settings layout's own words ----------------------------------------------------------------------------
function readCatalogDir(dir) {
  const table = new Map();
  for (const name of fs.readdirSync(dir)) {
    if (!name.endsWith(".xcstrings")) continue;
    const doc = JSON.parse(fs.readFileSync(path.join(dir, name), "utf8"));
    for (const [key, entry] of Object.entries(doc.strings ?? {})) table.set(key, entry.localizations ?? {});
  }
  return table;
}
const unitValue = (loc) => loc?.stringUnit?.value ?? null;

function layoutFindings() {
  const rel = "webviews/src/pages/settings/phase1Layout.json";
  const layout = JSON.parse(fs.readFileSync(path.join(repo, rel), "utf8"));
  const catalog = readCatalogDir(path.join(repo, "Packages/macOS/CmuxNext/Sources/CmuxNextSettingsWindow/Localizable.xcstrings.d"));
  // phase1Overhaul.ts derives these keys; the two must agree.
  const wanted = [];
  for (const group of layout.sidebarOrder ?? []) wanted.push([`settingsPage.layout.sidebar.${group.id}`, group.label]);
  const rows = new Map();
  for (const [page, spec] of Object.entries(layout.pages ?? {})) {
    for (const section of spec.sections ?? []) {
      wanted.push([`settingsPage.layout.section.${page}.${section.id}`, section.title]);
      // A row listed on two pages is drawn with its last title (phase1Overhaul.ts titlesMap).
      for (const row of section.rows ?? []) rows.set(row.key, row);
    }
  }
  for (const row of rows.values()) {
    if (row.title) wanted.push([`settingsPage.layout.row.${row.key}.title`, row.title]);
    if (row.summary) wanted.push([`settingsPage.layout.row.${row.key}.summary`, row.summary]);
  }
  const out = [];
  for (const [key, english] of wanted) {
    const locs = catalog.get(key);
    if (!locs) {
      out.push({ file: rel, line: 0, kind: "layout", text: `${key}: no catalog entry for "${english}"` });
      continue;
    }
    if (unitValue(locs.en) !== english) {
      out.push({ file: rel, line: 0, kind: "layout", text: `${key}: catalog English "${unitValue(locs.en)}" is not the layout's "${english}"` });
    }
    const missing = LOCALES.filter((l) => !unitValue(locs[l])?.trim());
    if (missing.length) out.push({ file: rel, line: 0, kind: "layout", text: `${key}: no ${missing.join(", ")}` });
  }
  return out;
}

// ---- run (only as a command; the test imports findingsIn) --------------------------------------------------------
if (process.argv[1] && import.meta.url === pathToFileURL(path.resolve(process.argv[1])).href) {
  const files = await shippedFiles();
  const allowedFiles = allowlist.files ?? {};
  const findings = [];
  for (const rel of files) {
    if (allowedFiles[`webviews/${rel}`]) continue;
    findings.push(...findingsIn(`webviews/${rel}`, fs.readFileSync(path.join(webviews, rel), "utf8")));
  }
  findings.push(...layoutFindings());
  for (const listed of Object.keys(allowedFiles)) {
    if (!fs.existsSync(path.join(repo, listed))) findings.push({ file: "scripts/l10n-allowlist.json", line: 0, kind: "allowlist", text: `${listed} no longer exists; remove it` });
  }

  if (findings.length) {
    for (const f of findings) console.log(`${f.file}:${f.line}: ${f.kind}: ${f.text}`);
    console.error(
      `\n${findings.length} user-facing strings in shipped web UI have no translation path (${files.length} shipped files read).\n` +
        "Move each into its page's catalog with all 21 languages (skills/cmux-localization/SKILL.md, glossary in\n" +
        "skills/cmux-localization/references/glossary.md). A product or model name goes in scripts/l10n-allowlist.json\n" +
        "`brandNames`; text that is not interface (a prompt for an agent, a log line) takes `// l10n-exempt: <why>`.",
    );
    process.exit(1);
  }
  console.log(`check-web-literals: ${files.length} shipped files, every user-facing string goes through a catalog`);
}
