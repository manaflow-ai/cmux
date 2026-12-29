import { createContext } from "react";

export type FileKind = "doc" | "code" | "log";

export type FileLang =
  | "rust"
  | "swift"
  | "typescript"
  | "javascript"
  | "python"
  | "go"
  | "markdown"
  | "html"
  | "css"
  | "data"
  | "shell"
  | "sql"
  | "image"
  | "video"
  | "log"
  | "text"
  | "code"
  | "doc";

export type LanguageIconArm = "lang-brand" | "lang-muted" | "lang-mono";
export type FileKindIconArm = "typed" | "code-only" | "page" | LanguageIconArm;

/** Optional gallery override so one sheet can render all file-icon arms side by side. */
export const FileKindIconArmContext = createContext<FileKindIconArm | undefined>(undefined);

export function isLanguageIconArm(arm: FileKindIconArm): arm is LanguageIconArm {
  return arm === "lang-brand" || arm === "lang-muted" || arm === "lang-mono";
}

const CODE =
  /\.(?:json|jsonl|ndjson|ya?ml|toml|ini|plist|csv|tsv|xml|ts|tsx|mts|cts|js|jsx|mjs|cjs|rs|swift|py|pyi|pyw|go|rb|java|kt|kts|c|h|cc|cpp|hpp|m|mm|cs|php|lua|zig|ex|exs|sh|bash|zsh|fish|ksh|sql|css|scss|sass|less|html|htm|vue|svelte|proto|graphql|gql)$/i;
const LOG = /\.(?:log|out|err|trace)$/i;

const EXT_LANG: Readonly<Record<string, FileLang>> = {
  rs: "rust",
  swift: "swift",
  ts: "typescript",
  tsx: "typescript",
  mts: "typescript",
  cts: "typescript",
  js: "javascript",
  jsx: "javascript",
  mjs: "javascript",
  cjs: "javascript",
  py: "python",
  pyi: "python",
  pyw: "python",
  go: "go",
  md: "markdown",
  mdx: "markdown",
  markdown: "markdown",
  html: "html",
  htm: "html",
  css: "css",
  scss: "css",
  sass: "css",
  less: "css",
  json: "data",
  jsonl: "data",
  ndjson: "data",
  toml: "data",
  yaml: "data",
  yml: "data",
  xml: "data",
  ini: "data",
  plist: "data",
  sh: "shell",
  zsh: "shell",
  bash: "shell",
  fish: "shell",
  ksh: "shell",
  sql: "sql",
  png: "image",
  jpg: "image",
  jpeg: "image",
  gif: "image",
  webp: "image",
  svg: "image",
  avif: "image",
  ico: "image",
  heic: "image",
  mov: "video",
  mp4: "video",
  webm: "video",
  mkv: "video",
  m4v: "video",
  log: "log",
  out: "log",
  err: "log",
  trace: "log",
  txt: "text",
};

const QUERY_HASH_RE = /[?#].*$/;
const LINE_RANGE_RE = /:\d+(?:[-:]\d+)?$/;

function stripPathSuffix(path: string): string {
  let out = path;
  if (out.includes("?") || out.includes("#")) out = out.replace(QUERY_HASH_RE, "");
  if (out.includes(":")) out = out.replace(LINE_RANGE_RE, "");
  return out;
}

/** What a path's file is, from its extension (a `:line`, `:start-end`, and query are ignored). */
export function fileKind(path: string): FileKind {
  const name = stripPathSuffix(path);
  if (LOG.test(name)) return "log";
  if (CODE.test(name)) return "code";
  return "doc";
}

/** Specific language or media type for a path's inline icon glyph. */
export function fileLang(path: string): FileLang {
  const name = stripPathSuffix(path);
  const slash = Math.max(name.lastIndexOf("/"), name.lastIndexOf("\\"));
  const base = slash < 0 ? name : name.slice(slash + 1);
  const dot = base.lastIndexOf(".");
  if (dot > 0 && dot < base.length - 1) {
    const ext = base.slice(dot + 1).toLowerCase();
    if (Object.prototype.hasOwnProperty.call(EXT_LANG, ext)) {
      const mapped = EXT_LANG[ext];
      if (mapped) return mapped;
    }
  }
  if (CODE.test(name)) return "code";
  return "doc";
}
