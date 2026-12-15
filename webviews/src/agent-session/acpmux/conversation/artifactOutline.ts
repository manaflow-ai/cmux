// Markdown heading outline extraction, jump navigation, and inert script-free print snapshots
// for ArtifactPanel (design/artifacts.md: Export as PDF always prints an inert, script-free snapshot).
import { documentName, previewHtml, type Artifact } from "./artifactPreview";
import { passiveDocument } from "./previewDocument";

export type OutlineHeading = {
  readonly id: string;
  readonly level: 1 | 2 | 3 | 4;
  readonly text: string;
  readonly index: number;
};

/** Strip fenced code blocks so `# comments` inside code fences never appear as document headings. */
function stripFencedCode(markdown: string): string {
  return markdown.replace(/^ {0,3}(`{3,}|~{3,})[^\n]*\n[\s\S]*?(?:^ {0,3}\1[^\n]*$|(?![\s\S]))/gm, "");
}

function slugify(text: string): string {
  return text
    .toLowerCase()
    .replace(/[`*_~[\]()]/g, "")
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-+|-+$/g, "");
}

function cleanHeadingText(raw: string): string {
  return raw
    .replace(/[ \t]+#+[ \t]*$/, "")
    .replace(/!\[([^\]]*)\]\([^)]*\)/g, "$1")
    .replace(/\[([^\]]+)\]\([^)]*\)/g, "$1")
    .replace(/`([^`]+)`/g, "$1")
    .replace(/\*\*([^*]+)\*\*/g, "$1")
    .replace(/__([^_]+)__/g, "$1")
    .replace(/\*([^*]+)\*/g, "$1")
    .replace(/\s+/g, " ")
    .trim();
}

/** Extract h1..h4 headings from a Markdown artifact in reading order. */
export function extractMarkdownOutline(markdown: string): OutlineHeading[] {
  const prose = stripFencedCode(markdown);
  const headings: OutlineHeading[] = [];
  const seen = new Map<string, number>();
  const re = /^ {0,3}(#{1,4})[ \t]+(.+?)[ \t]*$/gm;
  let match: RegExpExecArray | null;
  while ((match = re.exec(prose)) !== null) {
    const level = Math.min(4, Math.max(1, match[1]!.length)) as 1 | 2 | 3 | 4;
    const text = cleanHeadingText(match[2]!);
    if (!text) continue;
    const base = slugify(text) || `section-${headings.length + 1}`;
    const count = seen.get(base) ?? 0;
    seen.set(base, count + 1);
    const id = count === 0 ? base : `${base}-${count + 1}`;
    headings.push({ id, level, text, index: headings.length });
  }
  return headings;
}

/** Scroll the matching rendered heading inside `container` into view. */
export function scrollToOutlineHeading(container: HTMLElement | null, heading: OutlineHeading): boolean {
  if (!container) return false;
  const nodes = [...container.querySelectorAll<HTMLElement>("h1, h2, h3, h4")];
  const byText = nodes.find((node) => (node.textContent?.replace(/\s+/g, " ").trim() ?? "") === heading.text);
  const target = byText ?? nodes[heading.index];
  if (!target) return false;
  target.scrollIntoView?.({ behavior: "smooth", block: "start" });
  return true;
}

function escapeHtml(text: string): string {
  return text.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;");
}

/**
 * Build an inert, script-free HTML snapshot suitable for printing / Export as PDF.
 * Follows `design/artifacts.md`: scripts, inline handlers, `<link>` hints, and outbound hrefs
 * are stripped via `passiveDocument` before printing.
 */
export function buildInertPrintDocument(artifact: Artifact, fallbackTitle: string): string {
  const title = documentName(artifact) || fallbackTitle || "Artifact";
  const printStyle =
    "<style>@media print{body{margin:16mm;color:#111;background:#fff}}body{font-family:-apple-system,BlinkMacSystemFont,sans-serif;line-height:1.55;max-width:780px;margin:24px auto;padding:0 16px}pre,code{font-family:ui-monospace,SFMono-Regular,Menlo,monospace;white-space:pre-wrap;word-break:break-word}</style>";
  if (artifact.kind === "markdown") {
    return `<!doctype html><html><head><meta charset="utf-8"><meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data: blob:; style-src 'unsafe-inline'; script-src 'none'"><title>${escapeHtml(title)}</title>${printStyle}</head><body><article><pre>${escapeHtml(artifact.code)}</pre></article></body></html>`;
  }
  const raw = previewHtml(artifact);
  const inert = passiveDocument(raw);
  if (inert !== undefined) return inert;
  return `<!doctype html><html><head><meta charset="utf-8"><meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; script-src 'none'"><title>${escapeHtml(title)}</title>${printStyle}</head><body><pre>${escapeHtml(artifact.code)}</pre></body></html>`;
}

/** Trigger a client-side download when no native host save dialog is available. */
export function downloadArtifactFile(text: string, fileName: string, mimeType = "text/plain;charset=utf-8"): boolean {
  if (typeof document === "undefined" || typeof URL === "undefined" || typeof URL.createObjectURL !== "function") {
    return false;
  }
  const blob = new Blob([text], { type: mimeType });
  const href = URL.createObjectURL(blob);
  const anchor = document.createElement("a");
  anchor.href = href;
  anchor.download = fileName || "artifact.txt";
  anchor.rel = "noopener";
  document.body.appendChild(anchor);
  anchor.click();
  anchor.remove();
  window.setTimeout(() => URL.revokeObjectURL(href), 0);
  return true;
}
