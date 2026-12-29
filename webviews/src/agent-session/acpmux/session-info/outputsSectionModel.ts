import { documentName, type Artifact } from "../conversation/artifactPreview";
import { latestWrittenArtifacts } from "../conversation/writtenArtifactsModel";
import { finishedReplyDocuments } from "../conversation/artifactVersions";
import { renderPages } from "../conversation/renderCall";
import { PrefixFold } from "../conversation/prefixFlatMap";
import type { AcpmuxRow } from "../model";

/// Rows shown before Show more. A fold that would hold back one row shows it instead: "Show 1 more"
/// costs the row it saves (Lucas, 2026-11-05, Session Info lab: "output should be fold at 5").
export const OUTPUTS_SHOWN = 5;
const LINK = /https?:\/\/[^\s"'<>)\]`]+/g;
const PULL_REQUEST = /^https:\/\/github\.com\/[\w.-]+\/[\w.-]+\/pull\/\d+/;

export type OutputLink = { readonly url: string; readonly label: string };
/// A document the chat produced, by its title when it has one.
export type OutputArtifact = {
  readonly key: string;
  readonly title?: string;
  readonly artifact: Artifact;
};

// All three selectors retain their result when an unrelated tail update leaves their inputs
// unchanged. Cache the combined list by those results, not the transcript snapshot. Weak keys
// also avoid retaining the last closed chat (including chats with no finished documents).
type OutputByWrites = WeakMap<ReturnType<typeof latestWrittenArtifacts>, OutputArtifact[]>;
type OutputByDocuments = WeakMap<ReturnType<typeof finishedReplyDocuments>, OutputByWrites>;
const artifactOutputs = new WeakMap<ReturnType<typeof renderPages>, OutputByDocuments>();

/// The chat's artifacts, oldest first: each render card's latest page (renderCall.ts `renderPages`;
/// its title, else its page's), then each document its finished replies drew, each text once.
export function outputArtifacts(rows: readonly AcpmuxRow[]): OutputArtifact[] {
  const pages = renderPages(rows);
  const documents = finishedReplyDocuments(rows);
  const writes = latestWrittenArtifacts(rows);
  let byDocuments = artifactOutputs.get(pages);
  if (!byDocuments) artifactOutputs.set(pages, (byDocuments = new WeakMap()));
  let byWrites = byDocuments.get(documents);
  if (!byWrites) byDocuments.set(documents, (byWrites = new WeakMap()));
  const kept = byWrites.get(writes);
  if (kept) return kept;

  const found: OutputArtifact[] = [];
  const seen = new Set<string>();
  if (pages.size > 0) {
    const seenPages = new Set<unknown>();
    for (const page of pages.values()) {
      if (seenPages.has(page)) continue;
      seenPages.add(page);
      const call = page.calls[page.calls.length - 1]!;
      const artifact: Artifact = {
        kind: "html",
        lang: "html",
        code: call.html,
        render: page.first,
      };
      seen.add(call.html);
      found.push({
        key: `render:${page.first}`,
        title: call.title || documentName(artifact) || undefined,
        artifact,
      });
    }
  }
  // The same seen set deduplicates finished documents against renders and each other.
  for (let i = 0; i < documents.length; i += 1) {
    const artifact = documents[i]!;
    if (seen.has(artifact.code)) continue;
    seen.add(artifact.code);
    found.push({
      key: `document:${found.length}`,
      title: documentName(artifact) || undefined,
      artifact,
    });
  }
  // Each file once, as its last completed write (not the last row that wrote it).
  for (const [path, { artifact }] of writes) {
    const slash = path.lastIndexOf("/");
    found.push({
      key: `file:${path}`,
      title: documentName(artifact) || (slash === -1 ? path : path.slice(slash + 1)),
      artifact,
    });
  }
  byWrites.set(writes, found);
  return found;
}

/// Each reply's links, kept while the row is the same object (a streamed update replaces only the
/// live row).
const TRAILING_LINK_PUNCT = /[.,;:!?]+$/;
const rowLinks = new WeakMap<AcpmuxRow, readonly string[]>();
const NO_LINKS: readonly string[] = [];
function replyLinks(row: AcpmuxRow): readonly string[] {
  if (row.kind !== "assistant" || !row.text) return NO_LINKS;
  let found = rowLinks.get(row);
  if (found) return found;
  if (!row.text.includes("://")) {
    rowLinks.set(row, NO_LINKS);
    return NO_LINKS;
  }
  const urls: string[] = [];
  LINK.lastIndex = 0;
  for (let match = LINK.exec(row.text); match !== null; match = LINK.exec(row.text)) {
    urls.push(match[0].replace(TRAILING_LINK_PUNCT, ""));
  }
  found = urls.length ? urls : NO_LINKS;
  rowLinks.set(row, found);
  return found;
}

/// The links of every reply, read again only past the rows an update kept (prefixFlatMap.ts), and
/// listed again only when they changed: a streamed token walks neither the chat's rows nor its links.
const links = new PrefixFold<AcpmuxRow, string, OutputLink[]>(replyLinks, (urls) => {
  const seen = new Set<string>();
  const found: OutputLink[] = [];
  for (const url of urls) {
    if (seen.has(url) || PULL_REQUEST.test(url)) continue;
    seen.add(url);
    found.push({
      url,
      label: url.replace(/^https?:\/\/(www\.)?/, "").replace(/\/$/, ""),
    });
  }
  return found;
});

/// The web links the chat's replies gave, oldest first, each once; pull requests are left out.
export function outputLinks(rows: readonly AcpmuxRow[]): OutputLink[] {
  return links.read(rows);
}

/// A page the pane beside the chat can open: http(s) on localhost or 127.0.0.1 with no user info,
/// the rule the host's preview applies (URL+AgentPanePreview.swift).
export function opensBeside(url: string): boolean {
  const protoEnd = url.indexOf("://");
  if (protoEnd > 0) {
    const hostStart = protoEnd + 3;
    const first = url.charCodeAt(hostStart);
    // Any non-localhost alphabetic authority without userinfo/escapes cannot parse to localhost or 127.0.0.1.
    if ((first >= 97 && first <= 122) || (first >= 65 && first <= 90)) {
      let hostEnd = hostStart;
      let complex = false;
      while (hostEnd < url.length) {
        const c = url.charCodeAt(hostEnd);
        if (c === 47 || c === 63 || c === 35 || c === 58) break;
        if (c <= 32 || c === 64 || c === 92 || c === 37) {
          complex = true;
          break;
        }
        hostEnd += 1;
      }
      if (!complex && (hostEnd - hostStart !== 9 || url.slice(hostStart, hostEnd).toLowerCase() !== "localhost")) {
        return false;
      }
    }
  }
  try {
    const parsed = new URL(url);
    if (parsed.protocol !== "http:" && parsed.protocol !== "https:") return false;
    if (parsed.username || parsed.password) return false;
    return parsed.hostname === "localhost" || parsed.hostname === "127.0.0.1";
  } catch {
    return false;
  }
}
