// One opened fence's live source. Opening may inspect history; a streamed delta reads only its
// indexed row and at most the bounded set of historical versions, never the whole transcript.
import { type Artifact } from "./artifactPreview";
import { rowUpdates, type RowUpdates } from "../rowUpdates";
import type { AcpmuxRow } from "../model";
import { artifactForIdentity, artifactVersions, replyDocuments, type ArtifactSourceRow } from "./artifactVersions";
import { latestWrittenArtifacts, type LatestWrite } from "./writtenArtifactsModel";

const VERSION_LIMIT = 64;
const EMPTY_VERSIONS: readonly Artifact[] = [];

export class ArtifactLiveSource {
  private index = -1;
  private length = 0;
  private accepted: Artifact;
  private versions: Artifact[] = [];
  private liveIndex = 0;
  private rowId = "";
  private producer?: RowUpdates;
  private sourceRevision = -Infinity;
  private disposed = false;

  constructor(opened: Artifact, rows: readonly ArtifactSourceRow[]) {
    this.accepted = opened;
    const identity = opened.identity;
    const nul = identity ? identity.indexOf("\u0000") : -1;
    this.rowId = identity ? (nul < 0 ? identity : identity.slice(0, nul)) : "";
    for (let i = 0; i < rows.length; i += 1) {
      if (rows[i]!.id === this.rowId) {
        this.index = i;
        break;
      }
    }
    this.length = rows.length;
    const docs: ReturnType<typeof replyDocuments>[number][] = [];
    for (let i = 0; i < rows.length; i += 1) {
      const row = rows[i]!;
      if (row.kind === "assistant" && row.text) {
        const found = replyDocuments(row);
        for (let j = 0; j < found.length; j += 1) docs.push(found[j]!);
      }
    }
    const allVersions = artifactVersions(docs, opened);
    const tailStart = Math.max(0, allVersions.length - VERSION_LIMIT);
    let foundIdx = -1;
    for (let i = tailStart; i < allVersions.length; i += 1) {
      if (allVersions[i]!.code === opened.code) {
        foundIdx = i - tailStart;
        break;
      }
    }
    if (foundIdx >= 0) {
      this.versions = tailStart > 0 ? allVersions.slice(tailStart) : allVersions;
      this.liveIndex = foundIdx;
    } else {
      const start = Math.max(0, allVersions.length - (VERSION_LIMIT - 1));
      this.versions = start > 0 ? allVersions.slice(start) : allVersions;
      this.liveIndex = this.versions.push(opened) - 1;
    }
    // The displayed code can lag the full source while the reveal drains at this same revision.
    this.read(rows);
  }

  read(rows: readonly ArtifactSourceRow[]) {
    if (this.disposed) return { artifact: this.accepted, versions: this.versions };
    const producer = rowUpdates(rows);
    if (producer && producer !== this.producer) {
      if (this.producer && producer.generation < this.producer.generation)
        return { artifact: this.accepted, versions: this.versions };
      this.producer = producer;
      this.sourceRevision = -Infinity;
    } else if (!producer && this.producer) return { artifact: this.accepted, versions: this.versions };
    if (rows[this.index]?.id !== this.rowId) {
      // A backward page moves existing rows by exactly the number added above them. New rows
      // appended below leave the old position unchanged; neither case scans loaded history.
      const shifted = this.index + rows.length - this.length;
      this.index = rows[shifted]?.id === this.rowId ? shifted : -1;
    }
    this.length = rows.length;
    const row = producer?.rowOf(this.rowId) ?? rows[this.index];
    const revision = row ? (producer?.orderOf(row as AcpmuxRow) ?? row.version) : -Infinity;
    const next =
      row && revision > this.sourceRevision && this.accepted.identity
        ? artifactForIdentity([row], this.accepted.identity)
        : undefined;
    if (next) {
      this.sourceRevision = revision;
      // Fold-local row versions can restart when a bounded tail is replayed. The producer's event
      // revision rejects stale content; the panel's own revision remains monotonic across handoff.
      this.accepted = {
        ...this.accepted,
        ...next,
        revision: Math.max((this.accepted.revision ?? 0) + 1, next.revision ?? 0),
      };
      const nextVersions = this.versions.slice();
      nextVersions[this.liveIndex] = this.accepted;
      this.versions = nextVersions;
    }
    return { artifact: this.accepted, versions: this.versions };
  }
  dispose() {
    this.disposed = true;
  }
}

/// An opened written file follows the file's later completed writes: the panel's live choice moves
/// to each rewrite that ends after the one it shows, and a chosen older version stays put
/// (ArtifactPanel). Failed or partial writes never replace it (toolArtifacts reads completed ones).
/// Its versions are the transcript scan's (App.tsx), so it lists none of its own.
export class WrittenArtifactLive {
  private accepted: Artifact;
  private seen?: LatestWrite;
  private disposed = false;

  constructor(opened: Artifact, rows: readonly AcpmuxRow[]) {
    this.accepted = { ...opened, identity: `file:${opened.path}`, revision: 0 };
    // Opening an earlier write shows it; only writes that end after opening move the panel on.
    this.seen = latestWrittenArtifacts(rows).get(opened.path!);
  }

  read(rows: readonly AcpmuxRow[]): { artifact: Artifact; versions: readonly Artifact[] } {
    if (this.disposed) return { artifact: this.accepted, versions: EMPTY_VERSIONS };
    const latest = latestWrittenArtifacts(rows).get(this.accepted.path!);
    const seen = this.seen;
    if (latest) {
      // Never move back: a replayed tail after a reconnect can end before the write already shown,
      // and an older end time never replaces a newer one, whatever produced the rows.
      const older = seen?.endedAt !== undefined && (latest.endedAt === undefined || latest.endedAt < seen.endedAt);
      if (!older) {
        // A completed rewrite with identical contents still advances the accepted time.
        // Keep the displayed revision stable unless the contents actually change.
        this.seen = latest;
        if (latest.artifact.code !== seen?.artifact.code && latest.artifact.code !== this.accepted.code)
          this.accepted = {
            ...latest.artifact,
            identity: this.accepted.identity,
            revision: (this.accepted.revision ?? 0) + 1,
          };
      }
    }
    return { artifact: this.accepted, versions: EMPTY_VERSIONS };
  }
  dispose() {
    this.disposed = true;
  }
}

/// The live source for an opened document: a streamed fence follows its row, a written file its
/// later completed writes. Others (a render card, a pasted document) have none.
export function artifactLiveSource(
  opened: Artifact,
  rows: readonly AcpmuxRow[],
): ArtifactLiveSource | WrittenArtifactLive | undefined {
  if (opened.path) return new WrittenArtifactLive(opened, rows);
  return opened.identity ? new ArtifactLiveSource(opened, rows) : undefined;
}

/// The live source's versions plus any finished versions a transcript scan found that it lacks: a
/// rewrite a later reply finished after opening goes after them, one a newly paged older reply
/// holds goes before them. Bounded like the live list.
export function mergeArtifactVersions(
  live: readonly Artifact[],
  scanned: readonly Artifact[] | undefined,
): readonly Artifact[] {
  if (!scanned?.length || scanned === live) return live;
  // Written files have no separate live version list. Their indexed history is already in
  // display order, so read only the bounded tail instead of scanning and copying every version.
  if (!live.length) return scanned.slice(-VERSION_LIMIT);
  const codes = new Set<string>();
  for (let i = 0; i < live.length; i += 1) codes.add(live[i]!.code);
  let first = -1;
  for (let i = 0; i < scanned.length; i += 1) {
    if (codes.has(scanned[i]!.code)) {
      first = i;
      break;
    }
  }
  const before: Artifact[] = [];
  if (first > 0) {
    for (let i = 0; i < first; i += 1) {
      const version = scanned[i]!;
      if (!codes.has(version.code)) before.push(version);
    }
  }
  const after: Artifact[] = [];
  const afterStart = first < 0 ? 0 : first;
  for (let i = afterStart; i < scanned.length; i += 1) {
    const version = scanned[i]!;
    if (!codes.has(version.code)) after.push(version);
  }
  if (before.length === 0 && after.length === 0) return live;
  const total = before.length + live.length + after.length;
  const merged = [...before, ...live, ...after];
  return total > VERSION_LIMIT ? merged.slice(total - VERSION_LIMIT) : merged;
}
