// Links in the markdown editor: what a link points at, GitHub-style heading anchors, and the
// batched, cached existence check of relative targets (`cmux.markdown.resolveLinks`).
import type { Node as ProseNode } from "@milkdown/kit/prose/model";
import { BlockIndex, headingsIn, type Entry } from "./headingIndex";

/** What following a link does. */
export type LinkKind = "anchor" | "markdown" | "file" | "external" | "mail" | "app" | "unsafe";

export interface ParsedLink {
  kind: LinkKind;
  href: string;
  /** For relative links: the path part, decoded, without `#fragment` or `?query`. */
  path: string;
  /** The `#fragment`, decoded, without `#`; "" when none. */
  anchor: string;
}

/** `cmux://workspace/ws_…`, `pane/…`, `tab/…`, `session/…`, `chief/…`, `group/…`, `agent/…` (with its `?host=&name=` hints) in the `cmux` scheme or a build's
 * `cmux-…` one; the host checks the ids again (DeepLink.parse) and opens nothing it does not know. An agent link's
 * percent-encoded or malformed hint is dropped by the host, never the link (schemas/deeplinks/agent-link.json). */
const APP_AUTHORITY = /^cmux(-[a-z0-9-]+)?:\/\//i;
const MAIL_SCHEME_RE = /^(mailto|tel):/i;
const HTTP_SCHEME_RE = /^https?:\/\//i;
const ANY_SCHEME_RE = /^[a-z][a-z0-9+.-]*:/i;
const SLUG_SUFFIX_RE = /-\d+$/;
const PASTED_URL_RE = /^(https?:\/\/|mailto:)[^\s<>"]+$/i;
const SLUG_STRIP_RE = /[^\p{L}\p{M}\p{N}\p{Pc}\- ]/gu;
const SPACE_RE = / /g;
const APP_ORDINARY =
  /^(workspace|pane|tab|session|chief|group)\/[A-Za-z0-9._~/-]+(\?[A-Za-z0-9._~=&-]+)?(#[A-Za-z0-9._~-]+)?$/i;
const APP_AGENT =
  /^agent\/[a-z0-9-]{1,64}\/(?!\.+(?:[?#]|$))[A-Za-z0-9._:-]{1,256}(\?[A-Za-z0-9._~=&%-]+)?(#[A-Za-z0-9._~-]+)?$/i;

function isAppLink(href: string): boolean {
  const marker = href.indexOf("://");
  if (!APP_AUTHORITY.test(href) || marker < 0) return false;
  const rest = href.slice(marker + 3);
  return APP_ORDINARY.test(rest) || APP_AGENT.test(rest);
}

const MARKDOWN_PATH = /\.(md|markdown|mdx|mdown|mkd)$/i;

function decode(text: string): string {
  if (!text.includes("%")) return text;
  try {
    return decodeURIComponent(text);
  } catch {
    return text;
  }
}

/** Classifies an href as the page follows it. */
export function parseLink(raw: string): ParsedLink {
  const href = raw.trim();
  const hash = href.indexOf("#");
  const anchor = hash >= 0 ? decode(href.slice(hash + 1)) : "";
  if (href.startsWith("#")) return { kind: "anchor", href, path: "", anchor };
  if (MAIL_SCHEME_RE.test(href)) return { kind: "mail", href, path: "", anchor: "" };
  if (HTTP_SCHEME_RE.test(href) || href.startsWith("//")) return { kind: "external", href, path: "", anchor: "" };
  // A cmux app link (a workspace, pane, tab or chat): the host opens it inside cmux, never in another app.
  if (isAppLink(href)) return { kind: "app", href, path: "", anchor: "" };
  if (ANY_SCHEME_RE.test(href) || !href) return { kind: "unsafe", href, path: "", anchor: "" };
  const q = href.indexOf("?");
  const cut = q < 0 ? hash : hash < 0 ? q : Math.min(q, hash);
  const path = decode(cut < 0 ? href : href.slice(0, cut));
  return { kind: MARKDOWN_PATH.test(path) ? "markdown" : "file", href, path, anchor };
}

/**
 * GitHub's heading anchor (github-slugger): lowercase, punctuation removed except `-` and `_`,
 * spaces to `-`. Letters and digits of every script stay.
 */
export function githubSlug(text: string): string {
  return text.trim().toLowerCase().replace(SLUG_STRIP_RE, "").replace(SPACE_RE, "-");
}

/** Slugs in document order, with GitHub's `-1`, `-2` suffixes for repeated headings. */
export class Slugger {
  private readonly seen = new Map<string, number>();

  slug(text: string): string {
    return this.next(githubSlug(text));
  }

  /** The slug of a heading whose `githubSlug` is `base`. */
  next(base: string): string {
    let slug = base;
    while (this.seen.has(slug)) {
      const count = (this.seen.get(base) ?? 0) + 1;
      this.seen.set(base, count);
      slug = `${base}-${count}`;
    }
    this.seen.set(slug, 0);
    return slug;
  }
}

export interface HeadingTarget {
  slug: string;
  text: string;
  level: number;
  pos: number;
}

/**
 * Each document's headings by their GitHub anchors, carried from edit to edit (headingIndex.ts).
 * A heading's anchor depends on the headings before it with the same `githubSlug`, and on those
 * whose slug is it with a `-1` (a repeat of "a" is "a-1", which is also the anchor of "A-1"): an
 * edit gives anchors again only to those. Every anchor link asks; a walk per edit grew with the file.
 */
const headingTextCache = new WeakMap<ProseNode, string>();

function headingText(node: ProseNode): string {
  let text = headingTextCache.get(node);
  if (text === undefined) {
    text = node.textContent;
    headingTextCache.set(node, text);
  }
  return text;
}

const headingSlugs = new BlockIndex<ProseNode>({
  find: (block) =>
    headingsIn(
      block,
      (node) => node.type.name === "heading",
      (heading) => githubSlug(headingText(heading)),
    ),
  ids: (bases) => {
    const slugger = new Slugger();
    return bases.map((base) => slugger.next(base));
  },
  parent: (key) => {
    const suffix = SLUG_SUFFIX_RE.exec(key);
    return suffix ? key.slice(0, suffix.index) : null;
  },
});

function target(entry: Entry<ProseNode>): HeadingTarget {
  return {
    slug: entry.id,
    text: headingText(entry.value),
    level: Number(entry.value.attrs.level ?? 1),
    pos: entry.pos,
  };
}

/** Each document's `headingTargets`: the link form's suggestions ask on each key. */
const targetsByDoc = new WeakMap<ProseNode, readonly HeadingTarget[]>();

/** Every heading of a document with its GitHub anchor, in order. */
export function headingTargets(doc: ProseNode): readonly HeadingTarget[] {
  let targets = targetsByDoc.get(doc);
  if (!targets) {
    targets = headingSlugs.entries(doc).map(target);
    targetsByDoc.set(doc, targets);
  }
  return targets;
}

/** Indexes `doc`'s headings now, so the first edit after reads only its own blocks. */
export function indexHeadings(doc: ProseNode): void {
  headingSlugs.entries(doc);
}

/** The live ProseMirror position of the `index`-th heading of `doc`, or undefined. */
export function headingPosition(doc: ProseNode, index: number): number | undefined {
  return headingSlugs.entries(doc)[index]?.pos;
}

/** Monotonic version incremented when headings are added, removed, or edited (not on pos-only shifts). */
export function headingStructureVersion(doc: ProseNode): number {
  return headingSlugs.structureVersion(doc);
}

/**
 * Carries the heading index from `before` to `after` (an edit of it): the anchors `after` gained or
 * lost, or null when any may have (`before` had no index).
 */
export function stepHeadings(before: ProseNode, after: ProseNode): ReadonlySet<string> | null {
  return headingSlugs.step(before, after)?.changedIds ?? null;
}

/** The heading entry an anchor names: its exact slug, then its `githubSlug` (anchors are unique). */
function headingEntry(doc: ProseNode, anchor: string): Entry<ProseNode> | undefined {
  const wanted = anchor.trim();
  return headingSlugs.byId(doc, wanted) ?? headingSlugs.byId(doc, githubSlug(wanted));
}

/** Whether a heading of `doc` has the anchor `anchor`, as `findHeading` finds one. */
export function hasHeading(doc: ProseNode, anchor: string): boolean {
  return headingEntry(doc, anchor) !== undefined;
}

/** The heading an anchor names (exact slug, then case-insensitive), or undefined. */
export function findHeading(doc: ProseNode, anchor: string): HeadingTarget | undefined {
  const entry = headingEntry(doc, anchor);
  return entry && target(entry);
}

/** The answer for one relative path of `cmux.markdown.resolveLinks`. */
export interface ResolvedLink {
  exists: boolean;
  /** The absolute path, when it exists (or would, inside the workspace). */
  path?: string;
  kind?: "markdown" | "file" | "directory";
}

export type ResolveLinks = (from: string, paths: string[]) => Promise<Record<string, ResolvedLink>>;

/**
 * Batches and caches existence checks: `request` collects paths, one host call per tick answers
 * them, and `get` reads the cache (undefined while pending). Cached per source file.
 */
export class LinkResolver {
  private readonly cache = new Map<string, ResolvedLink>();
  private readonly pending = new Set<string>();
  private from = "";
  private flush: Promise<void> | null = null;
  private generation = 0;

  constructor(
    private readonly resolve: ResolveLinks | null,
    private readonly onResolved: () => void,
  ) {}

  /** The file links are relative to. A new file clears the cache. */
  setFrom(from: string): void {
    if (from === this.from) return;
    this.from = from;
    this.cache.clear();
    this.pending.clear();
    this.generation++;
  }

  /** Forgets every answer (a file was created or deleted). */
  invalidate(): void {
    this.cache.clear();
    this.generation++;
  }

  get(path: string): ResolvedLink | undefined {
    return this.cache.get(path);
  }

  request(paths: Iterable<string>): void {
    if (!this.resolve) return;
    for (const path of paths) if (path && !this.cache.has(path)) this.pending.add(path);
    if (!this.pending.size || this.flush) return;
    this.flush = Promise.resolve().then(async () => {
      const batch = [...this.pending];
      this.pending.clear();
      const generation = this.generation;
      try {
        const answers = await this.resolve!(this.from, batch);
        if (generation !== this.generation) return;
        for (const path of batch) this.cache.set(path, answers?.[path] ?? { exists: false });
        this.onResolved();
      } catch {
        // No answer: the links stay unchecked (not shown broken).
      } finally {
        this.flush = null;
        if (this.pending.size) this.request([]);
      }
    });
  }
}

/** Relative link paths in a document, or between two positions (link marks and images), for `LinkResolver.request`. */
export function relativeLinkPaths(doc: ProseNode, from = 0, to = doc.content.size): Set<string> {
  const paths = new Set<string>();
  doc.nodesBetween(from, to, (node) => {
    for (const mark of node.marks) {
      if (mark.type.name !== "link") continue;
      const link = parseLink(String(mark.attrs.href ?? ""));
      if ((link.kind === "markdown" || link.kind === "file") && link.path) paths.add(link.path);
    }
    return true;
  });
  return paths;
}

/** The direct link URL a pasted text is, or null (one http(s) or mailto URL, nothing else). */
export function pastedURL(text: string): string | null {
  const value = text.trim();
  return PASTED_URL_RE.test(value) ? value : null;
}
