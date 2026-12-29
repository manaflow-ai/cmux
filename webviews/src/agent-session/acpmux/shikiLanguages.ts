// Languages the bundled pane highlights (acpmux/shiki aliases `shiki` to these). A file in
// any other language renders as plain text: Pierre throws for a language Shiki lacks.

/// Shiki language ids shipped in the bundle, each with the aliases that resolve to it.
export const HIGHLIGHTED_LANGUAGES: Record<string, string[]> = {
  typescript: ["ts", "mts", "cts"],
  tsx: [],
  javascript: ["js", "mjs", "cjs"],
  jsx: [],
  json: [],
  jsonc: [],
  markdown: ["md"],
  css: [],
  scss: [],
  html: [],
  shellscript: ["bash", "sh", "shell", "zsh"],
  python: ["py"],
  rust: [],
  go: [],
  swift: [],
  yaml: ["yml"],
  toml: [],
  sql: [],
  diff: [],
  c: [],
  java: [],
  kotlin: [],
  zig: [],
  lua: [],
  make: ["makefile"],
  dockerfile: [],
};

const highlighted = new Set<string>();
for (const id in HIGHLIGHTED_LANGUAGES) {
  if (!Object.hasOwn(HIGHLIGHTED_LANGUAGES, id)) continue;
  highlighted.add(id);
  const aliases = HIGHLIGHTED_LANGUAGES[id]!;
  for (let i = 0; i < aliases.length; i += 1) highlighted.add(aliases[i]!);
}

export const isHighlighted = (lang: string) => highlighted.has(lang);

/// Names whose language is not their extension.
const BY_NAME_MAP = new Map<string, string>([
  ["makefile", "make"],
  ["dockerfile", "dockerfile"],
]);
/// Extensions that name a bundled language under another id; any other extension that is one of
/// the bundle's ids or aliases is its own language.
const BY_EXTENSION: Record<string, string> = {
  rs: "rust",
  h: "c",
  kt: "kotlin",
  kts: "kotlin",
  htm: "html",
  yml: "yaml",
  sh: "shellscript",
  zsh: "shellscript",
  bash: "shellscript",
};

const EXTENSION_LANG_MAP = new Map<string, string>();
for (const lang of highlighted) EXTENSION_LANG_MAP.set(lang, lang);
for (const ext in BY_EXTENSION) {
  if (!Object.hasOwn(BY_EXTENSION, ext)) continue;
  const lang = BY_EXTENSION[ext]!;
  if (highlighted.has(lang)) EXTENSION_LANG_MAP.set(ext, lang);
}

function lowerIfNeeded(text: string): string {
  for (let i = 0; i < text.length; i += 1) {
    const code = text.charCodeAt(i);
    if ((code >= 65 && code <= 90) || code >= 128) return text.toLowerCase();
  }
  return text;
}

/// The bundled language a file is highlighted in, by its name, else "text" (a read's lines,
/// conversation/HighlightedLines.tsx). Read here rather than through Pierre's own table, so it needs
/// nothing of @pierre/diffs.
export function fileLanguage(path: string): string {
  const slash = path.lastIndexOf("/");
  const dot = path.lastIndexOf(".");
  if (dot > slash) {
    if (dot + 1 >= path.length) return "text";
    return EXTENSION_LANG_MAP.get(lowerIfNeeded(path.slice(dot + 1))) ?? "text";
  }
  const rawName = slash < 0 ? path : path.slice(slash + 1);
  return BY_NAME_MAP.get(lowerIfNeeded(rawName)) ?? "text";
}
