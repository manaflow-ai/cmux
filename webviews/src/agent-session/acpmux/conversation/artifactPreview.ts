// A document a reply carries in a fence (cx-ncc.63, Claude parity): HTML, SVG and Markdown open in the
// side panel beside the chat (ArtifactPanel.tsx), drawn as they render with their source a tab away.
import { createContext } from "react";

export type ArtifactKind = "html" | "svg" | "markdown";
export type Artifact = {
  kind: ArtifactKind;
  lang: string;
  code: string;
  /// The render card it came from (its key, renderCall.ts `renderPages`), whose pages are its versions.
  render?: string;
  /// Stable row/fence identity and the accepted source revision while a reply streams.
  identity?: string;
  revision?: number;
  /** Full file identity when the artifact came from a completed write. */
  path?: string;
  /** A reply's table opened on its own (TableBlock.tsx): the panel names it "Table" when it has no heading. */
  table?: boolean;
};

const KINDS: Record<string, ArtifactKind> = {
  html: "html",
  jsx: "html",
  tsx: "html",
  htm: "html",
  xhtml: "html",
  // A page the reply runs inline (renderCall.ts); its rewrites are versions of one document.
  "cmux-render": "html",
  svg: "svg",
  markdown: "markdown",
  md: "markdown",
};

/// The kind of document a fence holds, when the panel can draw it: its language, or an `xml` fence
/// that holds one SVG image.
const XML_SVG_RE = /^\s*(<\?xml[^>]*\?>\s*)?<svg[\s>]/i;

export function artifactKind(lang: string | undefined, code: string): ArtifactKind | undefined {
  const name = (lang ?? "").toLowerCase();
  const kind = KINDS[name];
  if (kind) return kind;
  if (name === "xml" && XML_SVG_RE.test(code)) return "svg";
  return undefined;
}

/// The HTML the render frame draws for a preview: an SVG image centered and fit to the panel.
export function previewHtml(artifact: Artifact): string {
  if (artifact.kind !== "svg") return artifact.code;
  return `<style>body{display:flex;min-height:100vh;margin:0;align-items:center;justify-content:center}svg{max-width:100%;height:auto}</style>${artifact.code}`;
}

/// The name a saved document is offered under: an HTML or SVG `<title>`, a Markdown document's first
/// heading; empty when it has none (the host names it).
const CODE_FENCE_RE = /^ {0,3}(`{3,}|~{3,})[^\n]*\n[\s\S]*?(?:^ {0,3}\1[^\n]*$|(?![\s\S]))/gm;
const MD_HEADING_RE = /^ {0,3}#{1,6}[ \t]+(.+?)(?:[ \t]+#+)?[ \t]*$/m;
const HTML_TITLE_RE = /<title[^>]*>([^<]*)<\/title>/i;
const HTML_ENTITY_RE = /&(amp|lt|gt|quot|#39);/g;
const WS_RUN_RE = /\s+/g;

export function documentName(artifact: Artifact): string {
  if (artifact.kind === "markdown") {
    // A `#` line inside a code fence is code, not a heading.
    const code = artifact.code;
    const prose = code.includes("```") || code.includes("~~~") ? code.replace(CODE_FENCE_RE, "") : code;
    const heading = MD_HEADING_RE.exec(prose);
    return (heading?.[1] ?? "").replace(WS_RUN_RE, " ").trim();
  }
  const title = HTML_TITLE_RE.exec(artifact.code)?.[1] ?? "";
  if (!title) return "";
  const decoded = title.includes("&") ? title.replace(HTML_ENTITY_RE, (_, name: string) => ENTITIES[name]!) : title;
  return decoded.replace(WS_RUN_RE, " ").trim();
}

/** Prefer a document's own title, then the filename recorded by its completed write. */
export function artifactFileName(artifact: Artifact): string {
  const title = documentName(artifact);
  if (title) return title;
  const path = artifact.path;
  if (!path) return "";
  const sep = Math.max(path.lastIndexOf("/"), path.lastIndexOf("\\"));
  return sep < 0 ? path : path.slice(sep + 1);
}

const ENTITIES: Record<string, string> = { amp: "&", lt: "<", gt: ">", quot: '"', "#39": "'" };

/// Opens a fence in the side panel; unset where the page has none (a gallery, a test).
export const ArtifactContext = createContext<((artifact: Artifact) => void) | undefined>(undefined);
/// True inside the side panel's own document: a table there is already open, so it offers no Open.
export const InArtifactPanel = createContext(false);
