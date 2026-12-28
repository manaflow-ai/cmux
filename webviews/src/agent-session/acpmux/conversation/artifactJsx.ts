import runtime from "virtual:cmux-artifact-runtime";

/** Preserve source literally; neither JSX strings nor a closing script can escape its container. */
const HTML_ESC_RE = /[&<>]/g;
const HTML_ESC: Record<string, string> = { "&": "&amp;", "<": "&lt;", ">": "&gt;" };
const SAFE_RUNTIME = runtime.replace(/<\/script/gi, "<\\/script");

export function jsxDocument(code: string): string {
  const text = code.replace(HTML_ESC_RE, (ch) => HTML_ESC[ch]!);
  return `<div id="artifact-root"></div><template id="artifact-source">${text}</template><script>${SAFE_RUNTIME}</script>`;
}
