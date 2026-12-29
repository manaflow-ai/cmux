import { bundledLanguages } from "shiki";
import { diffLanguages, type DiffLanguageRegistry } from "./diff-languages/registry";

const markdownLanguages = new Set(["markdown", "mdx"]);

const FENCED_SELF_LANGUAGES = [
  "c",
  "clojure",
  "coffee",
  "cpp",
  "css",
  "dart",
  "diff",
  "docker",
  "elixir",
  "erlang",
  "fsharp",
  "go",
  "graphql",
  "handlebars",
  "html",
  "ini",
  "java",
  "javascript",
  "json",
  "jsonc",
  "jsonl",
  "julia",
  "kotlin",
  "latex",
  "less",
  "log",
  "lua",
  "make",
  "markdown",
  "mdx",
  "perl",
  "php",
  "powershell",
  "pug",
  "python",
  "r",
  "ruby",
  "rust",
  "scala",
  "scss",
  "shellscript",
  "sql",
  "swift",
  "toml",
  "tsx",
  "typescript",
  "xml",
  "yaml",
] as const;

const fencedLanguageByName: ReadonlyMap<string, string> = new Map<string, string>([
  ["bash", "shellscript"],
  ["c++", "cpp"],
  ["csharp", "csharp"],
  ["cs", "csharp"],
  ["dockerfile", "docker"],
  ["gql", "graphql"],
  ["groovy", "groovy"],
  ["js", "javascript"],
  ["kt", "kotlin"],
  ["md", "markdown"],
  ["objc", "objective-c"],
  ["patch", "diff"],
  ["py", "python"],
  ["rb", "ruby"],
  ["rs", "rust"],
  ["sh", "shellscript"],
  ["shell", "shellscript"],
  ["swift", "swift"],
  ["ts", "typescript"],
  ["yml", "yaml"],
  ["zsh", "shellscript"],
  ...FENCED_SELF_LANGUAGES.map((language): [string, string] => [language, language]),
]);

type DiffFileText = {
  additionLines?: unknown;
  deletionLines?: unknown;
  hunks?: unknown;
};

/// The Shiki language for one file of a diff (`text` when none applies). `fileDiff` lends its
/// first line to `#!` detection.
export function resolveDiffFileLanguage(
  filePath: string,
  parsedLanguage?: unknown,
  fileDiff?: DiffFileText | null,
  registry: DiffLanguageRegistry = diffLanguages,
): string {
  return registry.detect({ path: filePath, parsedLanguage, firstLine: firstFileLine(fileDiff) });
}

export function resolveDiffPreloadLanguages(
  filePath: string,
  parsedLanguage: unknown,
  fileDiff: DiffFileText | null | undefined,
  registry: DiffLanguageRegistry = diffLanguages,
): string[] {
  const fileLanguage = resolveDiffFileLanguage(filePath, parsedLanguage, fileDiff, registry);
  if (!markdownLanguages.has(fileLanguage) || (!fileDiff?.additionLines && !fileDiff?.deletionLines)) {
    return [fileLanguage];
  }
  const languages = new Set<string>([fileLanguage]);
  collectFenceLanguages(fileDiff.additionLines, languages);
  collectFenceLanguages(fileDiff.deletionLines, languages);
  if (languages.size === 1) return [fileLanguage];
  const out: string[] = [];
  for (const language of languages) out.push(language);
  return out;
}

const FENCE_LANG_RE = /^\s{0,3}(`{3,}|~{3,})\s*([^`~\s]+)?/;
const LEADING_BRACE_RE = /^\{\.?/;
const TRAILING_BRACE_RE = /[},].*$/;

function stripEol(line: string): string {
  let end = line.length;
  if (end > 0 && line.charCodeAt(end - 1) === 10) {
    end -= 1;
    if (end > 0 && line.charCodeAt(end - 1) === 13) end -= 1;
  }
  return end === line.length ? line : line.slice(0, end);
}

function collectFenceLanguages(value: unknown, languages: Set<string>): void {
  if (!Array.isArray(value)) return;
  for (let i = 0; i < value.length; i += 1) {
    const line = value[i];
    if (typeof line !== "string" || line.length < 4) continue;
    let pos = 0;
    while (pos < 3 && pos < line.length) {
      const c = line.charCodeAt(pos);
      if (c === 32 || c === 9 || c === 11 || c === 12 || c === 13 || c === 10) {
        pos += 1;
        continue;
      }
      if (c >= 160) {
        pos = -1;
        break;
      }
      break;
    }
    if (pos >= 0) {
      const ch = line.charCodeAt(pos);
      if (ch !== 96 && ch !== 126) continue;
    }
    const language = markdownFenceLanguage(stripEol(line));
    if (language != null) {
      languages.add(language);
    }
  }
}

export function markdownFenceLanguages(fileDiff: DiffFileText | null | undefined): string[] {
  if (!fileDiff?.additionLines && !fileDiff?.deletionLines) return [];
  const languages = new Set<string>();
  collectFenceLanguages(fileDiff.additionLines, languages);
  collectFenceLanguages(fileDiff.deletionLines, languages);
  if (languages.size === 0) return [];
  const out: string[] = [];
  for (const language of languages) out.push(language);
  return out;
}

/// Line 1 of either side, when a hunk starts there (a patch only carries hunk lines).
export function firstFileLine(fileDiff: DiffFileText | null | undefined): string | undefined {
  const hunk = Array.isArray(fileDiff?.hunks) ? (fileDiff.hunks[0] as Record<string, unknown> | undefined) : undefined;
  const side = (start: unknown, index: unknown, lines: unknown) =>
    start === 1 && typeof index === "number" && Array.isArray(lines) && typeof lines[index] === "string"
      ? stripEol(lines[index] as string)
      : undefined;
  if (hunk == null) {
    const lines = Array.isArray(fileDiff?.additionLines) ? fileDiff.additionLines : fileDiff?.deletionLines;
    return Array.isArray(lines) && typeof lines[0] === "string" ? stripEol(lines[0]) : undefined;
  }
  return (
    side(hunk.additionStart, hunk.additionLineIndex, fileDiff?.additionLines) ??
    side(hunk.deletionStart, hunk.deletionLineIndex, fileDiff?.deletionLines)
  );
}

function markdownFenceLanguage(line: string): string | undefined {
  const match = FENCE_LANG_RE.exec(line);
  if (match == null || match[2] == null) {
    return undefined;
  }
  const rawLanguage = match[2].replace(LEADING_BRACE_RE, "").replace(TRAILING_BRACE_RE, "").trim().toLowerCase();
  return (
    fencedLanguageByName.get(rawLanguage) ??
    (Object.prototype.hasOwnProperty.call(bundledLanguages, rawLanguage) ? rawLanguage : undefined)
  );
}
