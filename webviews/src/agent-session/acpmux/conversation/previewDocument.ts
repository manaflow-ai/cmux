// The document an inline preview frame draws (InlinePreview.tsx): a closed ```html or ```svg fence in
// a reply, behind the artifact policy (artifactSandbox.ts) with no network at all. The frame is
// sandboxed with `allow-scripts` and never `allow-same-origin`, so its document is an opaque origin
// that cannot reach the pane. The only script allowed is the client's own frame script,
// which carries a nonce made for that frame: the document's own scripts, handlers and `javascript:`
// URLs are refused by the policy, since text written before the frame existed cannot know the nonce.
// A document that carries script never previews inline (InlinePreview.tsx): it opens in the side
// panel, where Run is.
// leo-workspace design/artifacts.md.
import { ARTIFACT_POLICY, artifactFrameURL, artifactGallery, artifactNeedsRun } from "./artifactSandbox";
import { artifactKind, type ArtifactKind } from "./artifactPreview";

/// The frame's sandbox: scripts for the height reporter, and nothing else (no same-origin, top
/// navigation, popups, forms or modals).
export const INLINE_PREVIEW_SANDBOX = "allow-scripts";
/// The message the frame's reporter posts with its document's height.
export const INLINE_PREVIEW_SIZE = "cmux-preview-size";
export const INLINE_PREVIEW_MIN_HEIGHT = 48;
/// The tallest an inline preview draws until the reader expands it; a taller document scrolls.
export const INLINE_PREVIEW_MAX_HEIGHT = 480;
/// The tallest an expanded preview draws.
export const INLINE_PREVIEW_EXPANDED_MAX_HEIGHT = 4000;

/// The kind of document a closed fence previews inline: HTML or SVG (an ```svg fence, or an ```xml one
/// that holds one SVG image). JSX needs the artifact runtime and Markdown already draws as Markdown,
/// so both stay code cards with Open.
export function inlinePreviewKind(lang: string, code: string): Extract<ArtifactKind, "html" | "svg"> | undefined {
  const name = lang.toLowerCase();
  if (name === "jsx" || name === "tsx" || name === "cmux-render" || !code.trim()) return undefined;
  const kind = artifactKind(lang, code);
  return kind === "html" || kind === "svg" ? kind : undefined;
}

/// A fresh nonce for one frame.
export function previewNonce(): string {
  const bytes = new Uint8Array(16);
  crypto.getRandomValues(bytes);
  return Array.from(bytes, (byte) => byte.toString(16).padStart(2, "0")).join("");
}

/// The policy a frame's document runs under: the artifact policy, with scripts limited to `nonce`'s.
/// Without one, inline scripts run under the sandbox alone (the isolation test's case).
export function previewPolicy(nonce: string | undefined): string {
  return nonce ? ARTIFACT_POLICY.replace("script-src 'unsafe-inline'", `script-src 'nonce-${nonce}'`) : ARTIFACT_POLICY;
}

/// The frame's own script, the first to run in it: it reports the document's height to the parent
/// whenever it changes (ResizeObserver coalesces, so there is no timer, and it goes with the frame;
/// a height equal to the last one sent is not sent again: a pane drag changes the document's width,
/// firing the observer every frame, while its height moves only when the text rewraps),
/// and keeps the frame on its document: every link click is refused, and a `#fragment` scrolls to its
/// target here (in srcdoc a `#x` resolves against the parent page, so following it would leave). With
/// `inertDocument` that leaves no way for markup without script to navigate the frame; a frame that
/// leaves its document anyway is torn down by the parent (InlinePreview.tsx counts its loads), since
/// the policy is the document's and a page the frame navigated to would run without it.
const REPORTER = `(()=>{let last=-1;const post=()=>{const height=Math.ceil(document.documentElement.scrollHeight);if(height===last)return;last=height;parent.postMessage({type:"${INLINE_PREVIEW_SIZE}",height},"*");};new ResizeObserver(post).observe(document.documentElement);addEventListener("load",post);addEventListener("click",(event)=>{const link=event.target instanceof Element&&event.target.closest("a,area");if(!link)return;event.preventDefault();const href=link.getAttribute("href")||"";if(href.length>1&&href.startsWith("#")){const id=decodeURIComponent(href.slice(1));(document.getElementById(id)||document.getElementsByName(id)[0])?.scrollIntoView();}},true);})();`;

/// A link attribute and its value; the character before it keeps it an attribute boundary (text that
/// merely reads `href=` is renamed too, which only changes what the preview shows).
/// The boundary is a lookbehind, never consumed: a quote that closes one attribute's value is also
/// the boundary before the next (`<a xlink:href="#x"href="https://…">`).
const LINK_ATTRIBUTE = /(?<=[\s"'/])((?:xlink:)?href)(\s*=\s*)("[^"]*"|'[^']*'|[^\s"'=<>`]+)/gi;

/// The document with what the policy cannot stop made inert. Every link that leaves the document
/// (`href` and `xlink:href` other than a `#fragment` or an inline `data:`/`blob:` image): an engine
/// may resolve its host speculatively, which the policy does not stop, so it becomes `#` and the
/// original stays in `data-href` (a click on it is refused anyway). Every `http-equiv` attribute:
/// `<meta http-equiv="refresh">` is the one way markup with no script navigates its frame by itself
/// (neither the policy nor the sandbox stops it), to a page that would run without the policy. Every
/// `<link>` element: resource hints (`dns-prefetch`, `preconnect`) reach the network outside
/// `connect-src` and `default-src`. A tag or attribute name cannot be written with an entity or
/// split, and only ASCII case folds, so no spelling survives; an unknown `<cmux-inert-link>` does
/// nothing, and text that merely mentions either reads renamed in the preview (Code shows the source
/// as written).
const INERT_HINT = /http-equiv|<link[\s/>]|href\s*=/i;
const HTTP_EQUIV_RE = /http-equiv/gi;
const LINK_TAG_RE = /<link(?=[\s/>])/gi;
const SAFE_TARGET_RE = /^(?:data|blob):/i;

export function inertDocument(html: string): string {
  if (!INERT_HINT.test(html)) return html;
  return html
    .replace(HTTP_EQUIV_RE, "data-http-equiv")
    .replace(LINK_TAG_RE, "<cmux-inert-link")
    .replace(LINK_ATTRIBUTE, (whole, name: string, equals: string, value: string) => {
      const first = value.charCodeAt(0);
      const last = value.charCodeAt(value.length - 1);
      const start = first === 34 || first === 39 ? 1 : 0;
      const end = value.length > start && (last === 34 || last === 39) ? value.length - 1 : value.length;
      const target = start === 0 && end === value.length ? value : value.slice(start, end);
      if (target.charCodeAt(0) === 35 || SAFE_TARGET_RE.test(target)) return whole;
      // `#` unquoted and first: the rewrite may sit inside another attribute's value
      // (`title="href='x' …"`), where a quote it added would close that value and expose what
      // follows as live attributes; and the original value, last, ends exactly where it did, so the
      // rest of the tag reads as written (an unquoted `#` before `/>` would swallow the slash).
      return `${name}=# data-${name}${equals}${value}`;
    });
}

/// Whether this page can draw a preview's frame: only the app's own and the gallery can, any other (the dev server) shows the source.
export const previewFramed = (): boolean => artifactFrameURL() !== undefined || artifactGallery();

/// Scripted as written, or after the inert rewrite (`passiveDocument`): it shows its source.
export const previewScripted = (kind: "html" | "svg", code: string): boolean =>
  artifactNeedsRun(code) || artifactNeedsRun(inlinePreviewHtml(kind, code));

/// The inert document of script-free markup, or nil when the rewrite left it needing Run after all
/// (`artifactNeedsRun` of the result, parsed as the frame would): only then may it go to a frame
/// that allows inline script (the native artifact frame), since the rewrite is text, not a parse.
export function passiveDocument(html: string): string | undefined {
  const inert = inertDocument(html);
  return artifactNeedsRun(html) || artifactNeedsRun(inert) ? undefined : inert;
}

/// A policy of its own for a passive document in the native artifact frame, which writes the document
/// into itself under the frame's policy, and that allows inline script (Run uses the same frame). The
/// browser enforces every policy a document has, so with this one no script, handler or `javascript:`
/// URL the document carries runs, whatever `artifactNeedsRun` missed (its fragment parse never sees
/// `<body onload>`). The frame's own height reporter is not affected: it ran before the document did.
/// The document's own `http-equiv` was made inert (`inertDocument`), so only this meta is live.
const NO_SCRIPT = `<meta http-equiv="Content-Security-Policy" content="script-src 'none'">`;
/// A leading doctype (after any comments) stays first, so the document keeps its standards mode.
const LEADING_DOCTYPE = /^(?:\s*<!--[\s\S]*?-->)*\s*<!doctype[^>]*>/i;

/// The document the native artifact frame is sent for an inert, script-free preview (the inline
/// preview's and the side panel's): `NO_SCRIPT` first.
export function nativePassiveHtml(inert: string): string {
  const doctype = LEADING_DOCTYPE.exec(inert)?.[0] ?? "";
  return `${doctype}${NO_SCRIPT}${inert.slice(doctype.length)}`;
}

/// Turns off the browser's own DNS prefetch of the document's link targets.
const NO_DNS_PREFETCH = '<meta http-equiv="x-dns-prefetch-control" content="off">';

/// The document an inline preview draws, made inert (`inertDocument`): an SVG image centered at its
/// own size, no wider than the card (not the panel's 100vh fit, previewHtml: a frame sized from its
/// document's height would never shrink back from it). The native artifact frame takes this as is.
export function inlinePreviewHtml(kind: "html" | "svg", code: string): string {
  return inertDocument(
    kind === "svg"
      ? `<style>body{display:flex;justify-content:center}svg{max-width:100%;height:auto}</style>${code}`
      : code,
  );
}

/// The root `<svg>` tag's attributes, as written.
const SVG_ROOT = /<svg\b([^>]*)>/i;
/// The body's margin in the frame (renderBase.ts BASE: `margin:12px 14px`) around the image.
const FRAME_INSET_BLOCK = 24;
const FRAME_INSET_INLINE = 28;

const SVG_WIDTH_ATTR = /(?:^|\s)width\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+))/i;
const SVG_HEIGHT_ATTR = /(?:^|\s)height\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+))/i;
const SVG_VIEWBOX_ATTR = /(?:^|\s)viewBox\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+))/i;
const SVG_FULL_PERCENT = /^\s*100%\s*$/;
const SVG_PX_LENGTH = /^\s*(\d+(?:\.\d+)?)\s*(?:px)?\s*$/i;

function svgAttribute(tag: string, pattern: RegExp): string | undefined {
  const match = pattern.exec(tag);
  return match ? (match[1] ?? match[2] ?? match[3]) : undefined;
}

/// A root size attribute: px (bare or `px`), "fill" when absent or 100% (the image takes the frame's
/// width), nil for any other unit (em, %, …), whose drawn size the card cannot know.
function svgLength(value: string | undefined): number | "fill" | undefined {
  if (value === undefined || SVG_FULL_PERCENT.test(value)) return "fill";
  const match = SVG_PX_LENGTH.exec(value);
  return match ? Number(match[1]) : undefined;
}

/// The height an SVG preview's frame draws at, as CSS, before the frame has reported it: the image is
/// drawn as `inlinePreviewHtml` lays it out (its own width, at most the frame's less the body's
/// margin, and the height its viewBox, or its width and height, give that width), plus the body's
/// margin, in [min, max]. The card holds it from its first frame, so the frame's report lands on the
/// height already drawn and nothing under or over the card moves (the matrix's
/// agent-pane.artifact-panel#svg). `100cqw` is the card's width (`.cv-inline-preview` is the size
/// container). Nil when the root's size is in a unit the card cannot resolve, or it has no aspect.
export function svgPreviewHeight(code: string, min: number, max: number): string | undefined {
  const svg = svgSize(code);
  if (!svg) return undefined;
  const room = `100cqw - ${FRAME_INSET_INLINE}px`;
  const drawn = svg.width === "fill" ? `(${room})` : `min(${svg.width}px, ${room})`;
  return `clamp(${min}px, round(${drawn} * ${svg.ratio} + ${FRAME_INSET_BLOCK}px, 1px), ${max}px)`;
}

/// That height in px, in a frame `width` px wide and no taller than one that is not expanded.
export function svgPreviewSize(code: string, width: number): number | undefined {
  const svg = svgSize(code);
  if (!svg) return undefined;
  const room = width - FRAME_INSET_INLINE;
  const drawn = Math.round((svg.width === "fill" ? room : Math.min(svg.width, room)) * svg.ratio + FRAME_INSET_BLOCK);
  return Math.min(INLINE_PREVIEW_MAX_HEIGHT, Math.max(INLINE_PREVIEW_MIN_HEIGHT, drawn));
}

/// How wide the image is drawn, and its height for each px of that.
function svgSize(code: string): { width: number | "fill"; ratio: number } | undefined {
  const tag = SVG_ROOT.exec(code)?.[1];
  if (tag === undefined) return undefined;
  const width = svgLength(svgAttribute(tag, SVG_WIDTH_ATTR));
  const height = svgLength(svgAttribute(tag, SVG_HEIGHT_ATTR));
  if (width === undefined) return undefined;
  const box = svgAttribute(tag, SVG_VIEWBOX_ATTR)
    ?.trim()
    .split(/[\s,]+/)
    .map(Number);
  const ratio =
    box?.length === 4 && box[2]! > 0 && box[3]! > 0
      ? box[3]! / box[2]!
      : typeof width === "number" && typeof height === "number" && width > 0
        ? height / width
        : undefined;
  return ratio && Number.isFinite(ratio) ? { width, ratio } : undefined;
}

/// The `srcdoc` of an inline preview (the gallery, which has no native frame; a srcdoc frame takes
/// its parent's policy too, which in the app allows no inline script): the policy first, then the pane's theme, the frame's script and
/// the document. `nonce` set: only the frame's script runs. Unset: inline scripts run too, under the
/// sandbox alone.
export function inlinePreviewDocument(
  kind: "html" | "svg",
  code: string,
  theme: string,
  nonce: string | undefined,
): string {
  return previewFrameDocument(inlinePreviewHtml(kind, code), theme, nonce);
}

/// The `srcdoc` of a preview frame around `html`, which the caller has made inert (`inertDocument`):
/// the inline preview's, and the side panel's passive frame in the gallery (ArtifactPanel.tsx).
export function previewFrameDocument(html: string, theme: string, nonce: string | undefined): string {
  const script = nonce ? `<script nonce="${nonce}">${REPORTER}</script>` : `<script>${REPORTER}</script>`;
  // l10n-allow: HTML document syntax and CSP directives, not user-visible text.
  return `<!doctype html><meta http-equiv="Content-Security-Policy" content="${previewPolicy(nonce)}">${NO_DNS_PREFETCH}<style>${theme}</style>${script}${html}`;
}

/// The height a frame's report asks for, clamped to the card's bounds; nil for any other message.
export function reportedHeight(data: unknown, max: number): number | undefined {
  if (!data || typeof data !== "object") return undefined;
  const message = data as { type?: unknown; height?: unknown };
  if (message.type !== INLINE_PREVIEW_SIZE || typeof message.height !== "number" || !Number.isFinite(message.height))
    return undefined;
  return Math.min(max, Math.max(INLINE_PREVIEW_MIN_HEIGHT, Math.ceil(message.height)));
}
