// Extension-to-Monaco language mapping for MonacoFilePane. Every language ID here (except `json`,
// which has no Monarch basic-language entry) must be registered in `./monacoLanguages.ts`
// (verified by test/monaco-bundle-subset.test.ts).
export const EXT_LANG: Record<string, string> = {
  ts: "typescript",
  tsx: "typescript",
  mts: "typescript",
  js: "javascript",
  jsx: "javascript",
  mjs: "javascript",
  swift: "swift",
  rs: "rust",
  py: "python",
  go: "go",
  css: "css",
  scss: "scss",
  html: "html",
  xml: "xml",
  svg: "xml",
  json: "json",
  md: "markdown",
  mdx: "markdown",
  markdown: "markdown",
  sh: "shell",
  bash: "shell",
  zsh: "shell",
  yml: "yaml",
  yaml: "yaml",
  toml: "ini",
  sql: "sql",
  c: "c",
  h: "c",
  cpp: "cpp",
  cc: "cpp",
  dockerfile: "dockerfile",
};

export function languageForPath(path: string): string {
  const base = path.split("/").pop()?.toLowerCase() ?? "";
  if (base === "dockerfile") return "dockerfile";
  const dot = base.lastIndexOf(".");
  const ext = dot > 0 ? base.slice(dot + 1) : "";
  return EXT_LANG[ext] ?? "plaintext";
}
