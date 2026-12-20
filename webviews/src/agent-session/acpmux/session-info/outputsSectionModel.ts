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

export function filesWithoutPreview<File extends { path: string; canonical?: string }>(
  files: readonly File[],
  documents: readonly OutputArtifact[],
  existing: readonly { path: string; canonical?: string }[] = [],
): readonly File[] {
  if (!files.length || (!documents.length && !existing.length)) return files;
  const key = (path: string) => path.replace(/^\/private\/(tmp|var)\//, "/$1/");
  const paths = new Set<string>();
  for (const file of existing) paths.add(key(file.canonical ?? file.path));
  for (const { artifact } of documents) if (artifact.path) paths.add(key(artifact.path));
  return paths.size ? files.filter((file) => !paths.has(key(file.canonical ?? file.path))) : files;
}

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
  for (const page of new Set(pages.values())) {
    const call = page.calls.at(-1)!;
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
  // The same seen set deduplicates finished documents against renders and each other.
  for (const artifact of documents) {
    if (seen.has(artifact.code)) continue;
    seen.add(artifact.code);
    found.push({
      key: `document:${found.length}`,
      title: documentName(artifact) || undefined,
      artifact,
    });
  }
  // Each file once, as its last completed write (not the last row that wrote it).
  for (const [path, { artifact }] of writes)
    found.push({
      key: `file:${path}`,
      title: documentName(artifact) || path.split("/").pop(),
      artifact,
    });
  byWrites.set(writes, found);
  return found;
}

/// Each reply's links, kept while the row is the same object (a streamed update replaces only the
/// live row).
const rowLinks = new WeakMap<AcpmuxRow, string[]>();
const NO_LINKS: readonly string[] = [];
function replyLinks(row: AcpmuxRow): readonly string[] {
  if (row.kind !== "assistant" || !row.text) return NO_LINKS;
  let found = rowLinks.get(row);
  if (!found) rowLinks.set(row, (found = [...row.text.matchAll(LINK)].map(([url]) => url.replace(/[.,;:!?]+$/, ""))));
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
  try {
    const parsed = new URL(url);
    if (parsed.protocol !== "http:" && parsed.protocol !== "https:") return false;
    if (parsed.username || parsed.password) return false;
    return parsed.hostname === "localhost" || parsed.hostname === "127.0.0.1";
  } catch {
    return false;
  }
}
