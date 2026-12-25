// Compare the original full scan with the production warm-cache version selector.
// Run: bun run bench/artifact-version-lookup.bench.ts (from webviews).
// No React, row acquisition, or Markdown parsing is included in the timed lookup.
import assert from "node:assert/strict";
import {
  artifactVersions,
  finishedReplyDocuments,
  type ArtifactSourceRow,
} from "../src/agent-session/acpmux/conversation/artifactVersions";
import { documentName, type Artifact } from "../src/agent-session/acpmux/conversation/artifactPreview";

function reference(documents: readonly Artifact[], artifact: Artifact): Artifact[] {
  const name = documentName(artifact);
  if (!name) return [artifact];
  const versions: Artifact[] = [];
  const seen = new Set<string>();
  for (const document of documents) {
    if (document.kind !== artifact.kind || seen.has(document.code) || documentName(document) !== name) continue;
    seen.add(document.code);
    versions.push(document);
  }
  if (!seen.has(artifact.code)) {
    if (!artifact.identity || versions.length === 0) return [artifact];
    versions.push(artifact);
  }
  return versions;
}

let sink = 0;
function time(
  lookup: typeof artifactVersions,
  docs: readonly Artifact[],
  opened: Artifact,
  iterations: number,
): number {
  const start = performance.now();
  for (let i = 0; i < iterations; i += 1) {
    const result = lookup(docs, opened);
    sink += result.length + (result.at(-1)?.code.length ?? 0);
  }
  return ((performance.now() - start) * 1000) / iterations;
}
const median = (values: number[]) => values.sort((a, b) => a - b)[Math.floor(values.length / 2)]!;
for (const n of [10, 1000, 10000, 50000]) {
  const rows: ArtifactSourceRow[] = Array.from({ length: n }, (_, i) => ({
    id: String(i),
    version: 1,
    kind: "assistant",
    text:
      "\x60\x60\x60html\n<html><head><title>Report " +
      i +
      "</title></head><body><p>" +
      i +
      " " +
      "content ".repeat(64) +
      "</p></body></html>\n\x60\x60\x60",
  }));
  const docs = finishedReplyDocuments(rows);
  assert.equal(docs.length, n);
  const opened = { ...docs[n - 1]!, code: docs[n - 1]!.code + "\n", identity: "live" };
  assert.deepEqual(artifactVersions(docs, opened), reference(docs, opened));
  time(reference, docs, opened, 20);
  time(artifactVersions, docs, opened, 5000);
  const old: number[] = [];
  const cached: number[] = [];
  const iterations = n <= 10 ? 10000 : n <= 1000 ? 400 : n <= 10000 ? 50 : 15;
  for (let round = 0; round < 9; round += 1) {
    if (round % 2 === 0) {
      old.push(time(reference, docs, opened, iterations));
      cached.push(time(artifactVersions, docs, opened, 40000));
    } else {
      cached.push(time(artifactVersions, docs, opened, 40000));
      old.push(time(reference, docs, opened, iterations));
    }
  }
  const beforeUs = median(old);
  const cachedUs = median(cached);
  console.log(JSON.stringify({ documents: n, beforeUs, cachedUs, ratio: beforeUs / cachedUs }));
}
console.log(JSON.stringify({ sink }));
