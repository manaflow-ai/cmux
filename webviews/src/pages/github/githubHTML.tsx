// GitHub's own rendering of a body (`bodyHTML`, GitHubPullRequestDetails.swift), drawn the way
// github.com draws it (Leo, 2026-11-07: "is it possible to, like, just add the rendering for the
// links or whatever? Some of this is quite weird"): a bot's badge is its picture, `<details>` folds,
// `<sup>` is small. GitHub has already rendered the Markdown and sanitized the HTML in it; the page
// still trusts none of it. The HTML is parsed into an inert document (DOMParser runs no script and
// loads nothing), then rebuilt as React elements from an allowlist, so the page never sets HTML:
// - kept: text and the structure GitHub's own allowlist emits (paragraphs, headings, lists, quotes,
//   code, tables, details and summary, dl, sup and sub, kbd, line breaks, rules, emphasis);
// - a link opens through the host only when it is https, on the person's click;
// - an image loads only from GitHub's image proxy (camo) and its attachment hosts, the page CSP's
//   own list, or inline (`data:image/...`); any other is its alt text or nothing;
// - `<picture>` keeps its light and dark sources, so the scheme in use picks one, as on github.com;
// - `<details>` starts folded, whatever the body says;
// - every attribute but those named here is dropped (no class, style, id or event handler), and
//   script, style, forms, frames, embeds and SVG are dropped with their contents.
import { Fragment, type ReactNode } from "react";
import { sharedDOMParser } from "../../ui/domParser";
import { TaskCheckMark } from "../../ui/TaskCheckbox";
import { Link, openableLink, type Open } from "./githubLink";

/** The hosts GitHub serves a body's images from (PageDescriptor.githubImageSources). */
const IMAGE_HOSTS = new Set([
  "camo.githubusercontent.com",
  "private-user-images.githubusercontent.com",
  "user-images.githubusercontent.com",
  "avatars.githubusercontent.com",
]);

/** Elements drawn as themselves (their allowed attributes are read per tag below). */
const KEEP = new Set([
  "p",
  "div",
  "span",
  "br",
  "hr",
  "blockquote",
  "pre",
  "code",
  "kbd",
  "samp",
  "var",
  "strong",
  "b",
  "em",
  "i",
  "u",
  "del",
  "s",
  "ins",
  "mark",
  "small",
  "sup",
  "sub",
  "abbr",
  "q",
  "cite",
  "ul",
  "ol",
  "li",
  "dl",
  "dt",
  "dd",
  "details",
  "summary",
  "table",
  "thead",
  "tbody",
  "tfoot",
  "tr",
  "th",
  "td",
  "caption",
  "colgroup",
  "col",
]);

/** Elements dropped with everything in them. */
const DROP = new Set([
  "script",
  "style",
  "template",
  "noscript",
  "iframe",
  "frame",
  "frameset",
  "object",
  "embed",
  "applet",
  "form",
  "button",
  "textarea",
  "select",
  "option",
  "svg",
  "math",
  "canvas",
  "video",
  "audio",
  "link",
  "meta",
  "base",
  "head",
  "title",
]);

/** Parents whose whitespace text React must not draw (it is not allowed there). */
const NO_TEXT = new Set(["table", "thead", "tbody", "tfoot", "tr", "colgroup", "ul", "ol", "dl", "picture", "details"]);

/** How deep the rebuild goes; below this an element is its text, so a body of thousands of nested
 * tags cannot run the stack out. GitHub's own bodies nest a few levels. */
const MAX_DEPTH = 48;

/** An inline image the page's `img-src data:` already allows; it fetches and runs nothing. */
const DATA_IMAGE = /^data:image\/(png|gif|jpeg|webp|svg\+xml)[;,]/i;

const FAST_HTTPS_IMAGE_RE =
  /^https:\/\/([a-z0-9.-]+)(\/[A-Za-z0-9._~:/!$&()*+,;=-]*)?(?:\?[A-Za-z0-9._~:/!$&()*+,;=-]+)?$/;

function fastHttpsImageSource(url: string): string | null | undefined {
  const match = FAST_HTTPS_IMAGE_RE.exec(url);
  if (!match) return null;
  const host = match[1]!;
  const path = match[2];
  if (path && path.includes("/.")) return null;
  if (!IMAGE_HOSTS.has(host)) return undefined;
  if (path) return url;
  const queryStart = url.indexOf("?", 8);
  return queryStart < 0 ? `${url}/` : `${url.slice(0, queryStart)}/${url.slice(queryStart)}`;
}

/** `url` when the page may load it as an image: https on one of GitHub's image hosts, or an
 * inline image. */
export function imageSource(url: string | null | undefined): string | undefined {
  if (!url) return undefined;
  if (url.startsWith("https://")) {
    const fast = fastHttpsImageSource(url);
    if (fast !== null) return fast;
  } else if (DATA_IMAGE.test(url)) {
    return url;
  }
  try {
    const parsed = new URL(url);
    return parsed.protocol === "https:" && IMAGE_HOSTS.has(parsed.hostname) && !parsed.username && !parsed.password
      ? parsed.href
      : undefined;
  } catch {
    return undefined;
  }
}

const SRCSET_SEP_RE = /,\s+/;
const WS_SPLIT_RE = /\s+/;
const SRCSET_DESC_RE = /^\d+(\.\d+)?[wx]$/;
const PIXEL_SIZE_RE = /^\d{1,4}$/;
const COLOR_SCHEME_MEDIA_RE = /^\(prefers-color-scheme:\s*(dark|light)\)$/;
const ALIGN_STYLES = {
  left: { textAlign: "left" },
  center: { textAlign: "center" },
  right: { textAlign: "right" },
} as const;

/** A `srcset`'s candidates kept only when every URL in it may load. */
function parseImageSourceSet(value: string | null): { srcSet: string; firstSrc: string } | undefined {
  if (!value) return undefined;
  // Candidates part at a comma and a space; a data URL's own comma has none after it.
  const rawCandidates = value.split(SRCSET_SEP_RE);
  const kept: string[] = [];
  let firstSrc = "";
  for (let i = 0; i < rawCandidates.length; i += 1) {
    const candidate = rawCandidates[i]!.trim();
    if (!candidate) continue;
    const parts = candidate.split(WS_SPLIT_RE);
    if (parts.length > 2) return undefined;
    const source = imageSource(parts[0]);
    const descriptor = parts[1];
    if (!source || (descriptor && !SRCSET_DESC_RE.test(descriptor))) return undefined;
    if (!firstSrc) firstSrc = source;
    kept.push(descriptor ? `${source} ${descriptor}` : source);
  }
  return kept.length ? { srcSet: kept.join(", "), firstSrc } : undefined;
}

/** A width or height attribute as a number of pixels, nothing else. */
function size(value: string | null): number | undefined {
  if (!value || !PIXEL_SIZE_RE.test(value.trim())) return undefined;
  return Number(value);
}

/** A body's headings sit under the page's own: h3 and below, as GitHubMarkdown draws them. */
function headingTag(name: string): "h3" | "h4" | "h5" | "h6" {
  return `h${Math.min(6, Math.max(3, Number(name.slice(1)) + 2))}` as "h3";
}

function image(element: Element, key: number): ReactNode {
  // GitHub's responsive images: a srcset whose every candidate may load is kept, and an image with
  // only a srcset loads its first candidate (review of #38075, F2).
  const parsedSet = parseImageSourceSet(element.getAttribute("srcset"));
  const srcSet = parsedSet?.srcSet;
  const src = imageSource(element.getAttribute("src")) ?? parsedSet?.firstSrc;
  const alt = element.getAttribute("alt") ?? "";
  // An image off GitHub's proxy is its alt text, or nothing (a tracking pixel has none).
  if (!src) return alt ? <span key={key}>{alt}</span> : null;
  return (
    <img
      key={key}
      className="gh-md-img"
      src={src}
      srcSet={srcSet}
      alt={alt}
      width={size(element.getAttribute("width"))}
      height={size(element.getAttribute("height"))}
      loading="lazy"
      decoding="async"
      referrerPolicy="no-referrer"
      draggable={false}
    />
  );
}

/** `<picture>`: its prefers-color-scheme sources and its fallback image, nothing else. */
function picture(element: Element, key: number): ReactNode {
  const sources: ReactNode[] = [];
  let fallback: ReactNode = null;
  for (const child of element.children) {
    const name = child.localName;
    if (name === "source") {
      const media = child.getAttribute("media")?.trim() ?? "";
      const srcSet = parseImageSourceSet(child.getAttribute("srcset"))?.srcSet;
      if (srcSet && COLOR_SCHEME_MEDIA_RE.test(media)) {
        sources.push(<source key={sources.length} media={media} srcSet={srcSet} />);
      }
    } else if (name === "img") {
      fallback = image(child, 0);
    }
  }
  // No image GitHub's proxy serves: its alt text alone, and no source loads.
  if (!fallback || (fallback as { type?: unknown }).type !== "img") return fallback;
  return (
    <picture key={key}>
      {sources}
      {fallback}
    </picture>
  );
}

function children(element: Element, open: Open, depth: number): ReactNode[] {
  const out: ReactNode[] = [];
  const quiet = NO_TEXT.has(element.localName);
  const list = element.childNodes;
  for (let index = 0; index < list.length; index += 1) {
    const drawn = node(list[index]!, index, open, quiet, depth + 1);
    if (drawn != null && drawn !== false) out.push(drawn);
  }
  return out;
}

function node(child: ChildNode, key: number, open: Open, quiet: boolean, depth: number): ReactNode {
  if (child.nodeType === 3) {
    const text = child.textContent ?? "";
    return quiet && !text.trim() ? null : text;
  }
  if (child.nodeType !== 1) return null;
  // Too deep: its text alone, read without recursion.
  if (depth > MAX_DEPTH) return quiet ? null : (child.textContent ?? "");
  return element(child as Element, key, open, depth);
}

function element(el: Element, key: number, open: Open, depth: number): ReactNode {
  const name = el.localName;
  if (DROP.has(name)) return null;
  switch (name) {
    case "a": {
      // A heading's own anchor (`a.anchor`, its octicon) is github.com chrome, not the body.
      if (el.classList.contains("anchor") && !el.textContent?.trim()) return null;
      const href = el.getAttribute("href") ?? "";
      const inner = children(el, open, depth);
      return openableLink(href) ? (
        <Link key={key} href={href} open={open}>
          {inner}
        </Link>
      ) : (
        <Fragment key={key}>{inner}</Fragment>
      );
    }
    case "img":
      return image(el, key);
    case "picture":
      return picture(el, key);
    case "input": {
      // A task list's box (GitHub draws it disabled); anything else is a form control.
      if (el.getAttribute("type") !== "checkbox") return null;
      return <TaskCheckMark key={key} checked={el.hasAttribute("checked")} className="gh-md-task" />;
    }
    case "h1":
    case "h2":
    case "h3":
    case "h4":
    case "h5":
    case "h6": {
      const Tag = headingTag(name);
      return <Tag key={key}>{children(el, open, depth)}</Tag>;
    }
    case "table":
      return (
        <div key={key} className="gh-md-table">
          <table>{children(el, open, depth)}</table>
        </div>
      );
    case "li": {
      const box = el.querySelector(":scope > input[type=checkbox], :scope > p > input[type=checkbox]");
      return (
        <li key={key} data-task={box ? (box.hasAttribute("checked") ? "done" : "open") : undefined}>
          {children(el, open, depth)}
        </li>
      );
    }
    case "ol": {
      const start = size(el.getAttribute("start"));
      return (
        <ol key={key} start={start}>
          {children(el, open, depth)}
        </ol>
      );
    }
    case "th":
    case "td": {
      const Tag = name;
      const align = el.getAttribute("align");
      const span = (attribute: string) => {
        const value = size(el.getAttribute(attribute));
        return value && value <= 100 ? value : undefined;
      };
      return (
        <Tag
          key={key}
          colSpan={span("colspan")}
          rowSpan={span("rowspan")}
          style={align === "left" || align === "center" || align === "right" ? ALIGN_STYLES[align] : undefined}
        >
          {children(el, open, depth)}
        </Tag>
      );
    }
    case "details":
      // Folded at first, as a bot's long "Prompt for AI Agents" is on github.com.
      return <details key={key}>{children(el, open, depth)}</details>;
    case "br":
      return <br key={key} />;
    case "hr":
      return <hr key={key} />;
    case "col":
      return <col key={key} />;
    default: {
      if (!KEEP.has(name)) return <Fragment key={key}>{children(el, open, depth)}</Fragment>;
      const Tag = name as "p";
      return <Tag key={key}>{children(el, open, depth)}</Tag>;
    }
  }
}

/** `html` (GitHub's rendering of a body) as React elements, or null when this page cannot parse it. */
export function githubHTML(html: string, open: Open): ReactNode[] | null {
  const parser = sharedDOMParser();
  if (!parser) return null;
  const doc = parser.parseFromString(`<body>${html}</body>`, "text/html");
  return children(doc.body, open, 0);
}
