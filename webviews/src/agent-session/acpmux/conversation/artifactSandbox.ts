// Passive previews run public-safe markup in srcdoc. Explicit Run uses the native /artifact endpoint,
// whose response CSP and navigation delegate also deny self-navigation (CSP cannot).
export const ARTIFACT_FRAME_URL = "cmux-agent://render/artifact";
export const SHARED_ARTIFACT_FRAME_URL = "cmux-page://cmux.agent/__artifact";

/// Only the native agent pane origins and the Artifacts page (which shares the agent page's opaque
/// artifact host) provide the offline script frame. Other shared pages and web pages retain
/// source-only previews; the public gallery supplies its own fixture frame below.
let cachedArtifactHref: string | undefined;
let cachedArtifactEndpoint: string | undefined;

function fastArtifactEndpoint(href: string): string | undefined {
  if (href.startsWith("cmux-agent://pane")) {
    const next = href.charCodeAt(17);
    if (Number.isNaN(next) || next === 47 || next === 63 || next === 35) return ARTIFACT_FRAME_URL;
  } else if (href.startsWith("cmux-page://cmux.agent")) {
    const next = href.charCodeAt(22);
    if (Number.isNaN(next) || next === 47 || next === 63 || next === 35) return SHARED_ARTIFACT_FRAME_URL;
  } else if (href.startsWith("cmux-page://cmux.artifacts")) {
    const next = href.charCodeAt(26);
    if (Number.isNaN(next) || next === 47 || next === 63 || next === 35) return SHARED_ARTIFACT_FRAME_URL;
  }
  return undefined;
}

export function artifactFrameURL(): string | undefined {
  if (typeof location === "undefined") return undefined;
  const href = location.href;
  if (href === cachedArtifactHref) return cachedArtifactEndpoint;
  let endpoint = fastArtifactEndpoint(href);
  if (endpoint === undefined) {
    try {
      const page = new URL(href);
      if (!page.username && !page.password && !page.port) {
        const host = page.hostname.toLowerCase();
        if (page.protocol === "cmux-agent:" && host === "pane") endpoint = ARTIFACT_FRAME_URL;
        else if (page.protocol === "cmux-page:" && (host === "cmux.agent" || host === "cmux.artifacts"))
          endpoint = SHARED_ARTIFACT_FRAME_URL;
      }
    } catch {
      // A page with no usable URL has no native artifact endpoint.
    }
  }
  cachedArtifactHref = href;
  cachedArtifactEndpoint = endpoint;
  return endpoint;
}
export const artifactCanRender = () => artifactFrameURL() !== undefined;

export const artifactGallery = () =>
  typeof location !== "undefined" &&
  location.pathname.endsWith("/frame.html") &&
  (location.search.includes("entry") || location.search.includes("%")) &&
  new URLSearchParams(location.search).has("entry");
export const ARTIFACT_POLICY =
  "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data: blob:; media-src data: blob:; font-src data:; connect-src 'none'; frame-src 'none'; form-action 'none'; base-uri 'none'";
export function galleryArtifactDocument(html: string, theme: string): string {
  // l10n-allow: HTML document syntax and CSP directives, not user-visible text.
  return `<!doctype html><meta http-equiv="Content-Security-Policy" content="${ARTIFACT_POLICY}"><style>${theme}</style>${html}`;
}

/// Whether an artifact must wait for Run before it receives a frame with script capability. Parse in
/// an inert template when the browser provides one; if parsing is unavailable or throws, fall back to
/// a conservative source check. A false negative is never allowed to grant script capability.
export function artifactNeedsRun(code: string): boolean {
  if (typeof document !== "undefined" && typeof document.createElement === "function") {
    try {
      const template = document.createElement("template");
      template.innerHTML = code;
      for (const element of template.content.querySelectorAll("*")) {
        if (element.localName.toLowerCase() === "script") return true;
        const attrs = element.attributes;
        for (let i = 0; i < attrs.length; i += 1) {
          const attribute = attrs[i]!;
          if (attribute.name.toLowerCase().startsWith("on") || isJavaScriptURL(attribute.value)) return true;
        }
      }
      return false;
    } catch {
      // A parser failure is untrusted input: require explicit Run.
    }
  }
  const decoded = decodeEntities(code);
  const normalized = decoded.replace(CONTROL_CHARS_RE, "");
  return SCRIPT_OR_HANDLER_RE.test(decoded) || JS_SCHEME_RE.test(normalized);
}

// oxlint-disable-next-line no-control-regex -- Match the browser's normalization of a URL scheme.
const CONTROL_CHARS_RE = /[\u0000-\u0020\u007f-\u009f]/g;
const SCRIPT_OR_HANDLER_RE = /<\s*script\b|(?:\s|\/)on[a-z][\w:-]*\s*=/i;
const JS_SCHEME_RE = /javascript:/i;
const NAMED_ENTITY_RE = /&(colon|tab|newline);?/gi;
const NUMERIC_ENTITY_RE = /&#x([\da-f]+);?|&#(\d+);?/gi;
const NAMED_ENTITIES: Record<string, string> = { colon: ":", tab: "\t", newline: "\n" };

function isJavaScriptURL(value: string): boolean {
  if (!value.includes(":")) return false;
  return value.replace(CONTROL_CHARS_RE, "").toLowerCase().startsWith("javascript:");
}

function decodeEntities(value: string): string {
  if (!value.includes("&")) return value;
  return value
    .replace(NAMED_ENTITY_RE, (_, name: string) => NAMED_ENTITIES[name.toLowerCase()]!)
    .replace(NUMERIC_ENTITY_RE, (_, hex: string | undefined, decimal: string | undefined) => {
      const codePoint = Number.parseInt(hex ?? decimal!, hex ? 16 : 10);
      return Number.isInteger(codePoint) && codePoint >= 0 && codePoint <= 0x10ffff
        ? String.fromCodePoint(codePoint)
        : "";
    });
}
