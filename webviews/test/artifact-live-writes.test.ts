// l10n-allow-file: recorded tool fixtures, not shipped UI.
import { expect, test } from "bun:test";
import type { AcpmuxActivity, AcpmuxRow } from "../src/agent-session/acpmux/model";
import {
  artifactLiveSource,
  mergeArtifactVersions,
  WrittenArtifactLive,
} from "../src/agent-session/acpmux/conversation/artifactLive";
import { toolArtifacts } from "../src/agent-session/acpmux/conversation/artifactWrites";
import {
  latestWrittenArtifacts,
  writtenArtifacts,
  writtenArtifactVersions,
} from "../src/agent-session/acpmux/conversation/writtenArtifactsModel";
import { uniqueArtifacts } from "../src/agent-session/acpmux/conversation/artifactDedupe";
import { noteKeptPrefix } from "../src/agent-session/acpmux/conversation/prefixFlatMap";
import { outputArtifacts } from "../src/agent-session/acpmux/session-info/outputsSectionModel";

type Tool = NonNullable<AcpmuxActivity["tool"]>;
const doc = (text: string) => `<!doctype html>\n<html><body><h1>Release</h1><p>${text}</p></body></html>`;
const write = (id: string, text: string, fields: Partial<Tool> = {}): Tool => ({
  id,
  title: "Write release.html",
  kind: "edit",
  status: "completed",
  diffs: [{ path: "release.html", newText: doc(text) }],
  ...fields,
});
const row = (...tools: Tool[]): AcpmuxRow => ({
  id: `activity-${tools[0]!.id}`,
  version: 1,
  at: 0,
  kind: "activity",
  toolCount: tools.length,
  items: tools.map((tool) => ({ kind: "tool", text: "", tool })),
});
const opened = (tool: Tool) => toolArtifacts(tool)[0]!;

test("an open written file follows a later completed rewrite of the same file", () => {
  const first = write("w1", "Preparing release", { endedAt: 10 });
  const rows = [row(first)];
  const live = artifactLiveSource(opened(first), rows);
  expect(live).toBeInstanceOf(WrittenArtifactLive);
  const before = live!.read(rows).artifact;
  expect(before.code).toBe(doc("Preparing release"));
  expect(before.identity).toBe("file:release.html");

  const after = live!.read([...rows, row(write("w2", "Release ready", { endedAt: 20 }))]).artifact;
  expect(after.code).toBe(doc("Release ready"));
  expect(after.identity).toBe(before.identity);
  expect(after.revision!).toBeGreaterThan(before.revision!);
});

test("a failed, running or other-file write does not replace the open file", () => {
  const first = write("w1", "Preparing release", { endedAt: 10 });
  const live = new WrittenArtifactLive(opened(first), [row(first)]);
  const rows = [
    row(first),
    row(write("w2", "Broken", { status: "failed", endedAt: 20 })),
    row(write("w3", "Half", { status: "in_progress" })),
    row(write("w4", "Other", { endedAt: 30, diffs: [{ path: "other.html", newText: doc("Other") }] })),
  ];
  expect(live.read(rows).artifact.code).toBe(doc("Preparing release"));
});

test("opening an earlier write keeps it; only writes after opening move the panel on", () => {
  const first = write("w1", "Preparing release", { endedAt: 10 });
  const second = write("w2", "Release ready", { endedAt: 20 });
  const rows = [row(first), row(second)];
  const live = new WrittenArtifactLive(opened(first), rows);
  expect(live.read(rows).artifact.code).toBe(doc("Preparing release"));
  const third = write("w3", "Shipped", { endedAt: 30 });
  expect(live.read([...rows, row(third)]).artifact.code).toBe(doc("Shipped"));
});

test("rows replaced on reconnect that end before the shown write never move the preview back", () => {
  const first = write("w1", "Preparing release", { endedAt: 10 });
  const live = new WrittenArtifactLive(opened(first), [row(first)]);
  const second = write("w2", "Release ready", { endedAt: 20 });
  expect(live.read([row(first), row(second)]).artifact.code).toBe(doc("Release ready"));
  const revision = live.read([row(first), row(second)]).artifact.revision;
  // A fresh client's replayed tail holds only the earlier write: the preview stays on the newer one.
  const replay = [row(write("w1", "Preparing release", { endedAt: 10 }))];
  const after = live.read(replay).artifact;
  expect(after.code).toBe(doc("Release ready"));
  expect(after.revision).toBe(revision);
  // A write after the replay still moves it on.
  expect(live.read([...replay, row(write("w3", "Shipped", { endedAt: 30 }))]).artifact.code).toBe(doc("Shipped"));
});

test("identical rewrites advance the replay cutoff without changing the visible revision", () => {
  const first = write("same-first", "Original", { endedAt: 10 });
  const live = new WrittenArtifactLive(opened(first), [row(first)]);
  const before = live.read([row(first)]).artifact;
  const middle = write("same-middle", "Intermediate", { endedAt: 20 });
  const repeated = write("same-repeated", "Original", { endedAt: 30 });
  const after = live.read([row(first), row(middle), row(repeated)]).artifact;
  expect(after).toBe(before);
  // A reconnect can return an older same-body write before an intermediate version.
  expect(live.read([row(first)]).artifact).toBe(before);
  expect(live.read([row(middle)]).artifact).toBe(before);
  const newer = write("same-newer", "Newest", { endedAt: 40 });
  expect(live.read([row(newer)]).artifact.code).toBe(doc("Newest"));
});

test("concurrent writes: the last completed write wins, not the last row", () => {
  // The first call started first but ended last, so its contents are the file's.
  const slow = write("slow", "Slow, ended last", { startedAt: 1, endedAt: 40 });
  const fast = write("fast", "Fast, ended first", { startedAt: 2, endedAt: 30 });
  const rows = [row(slow), row(fast)];
  expect(latestWrittenArtifacts(rows).get("release.html")!.artifact.code).toBe(doc("Slow, ended last"));
  const outputs = outputArtifacts(rows).filter((item) => item.key === "file:release.html");
  expect(outputs.map((item) => item.artifact.code)).toEqual([doc("Slow, ended last")]);

  const live = new WrittenArtifactLive(opened(fast), [row(fast)]);
  expect(live.read(rows).artifact.code).toBe(doc("Slow, ended last"));
});

test("without end times the later write in the transcript wins", () => {
  const rows = [row(write("a", "First")), row(write("b", "Second"))];
  expect(latestWrittenArtifacts(rows).get("release.html")!.artifact.code).toBe(doc("Second"));
});

test("a disposed source stops following", () => {
  const first = write("w1", "Preparing release", { endedAt: 10 });
  const live = new WrittenArtifactLive(opened(first), [row(first)]);
  live.dispose();
  expect(live.read([row(first), row(write("w2", "Release ready", { endedAt: 20 }))]).artifact.code).toBe(
    doc("Preparing release"),
  );
});

test("written versions preserve transcript order and deduplication across paths, paging and reconnect", () => {
  const first = row(write("versions-a", "First", { endedAt: 40 }));
  const duplicate = row(write("versions-b", "First", { endedAt: 20 }));
  const other = row(write("versions-other", "First", { diffs: [{ path: "other.html", newText: doc("First") }] }));
  const pending = row(write("versions-pending", "Half", { status: "in_progress" }));
  const failed = row(write("versions-failed", "Failed", { status: "failed" }));
  const next = row(write("versions-c", "Second", { endedAt: 30 }));
  const completed = row(write("versions-pending", "Finished"));
  const tail = [first, duplicate, other, pending, failed, next];
  const paged = [row(write("versions-older", "Older")), ...tail];
  const updated = [first, duplicate, other, completed, failed, next];
  const replay = [next];
  for (const snapshot of [tail, paged, updated, replay, tail]) {
    for (const path of ["release.html", "other.html", "absent.html"]) {
      expect(writtenArtifactVersions(snapshot, path)).toEqual(
        uniqueArtifacts(writtenArtifacts(snapshot).filter((artifact) => artifact.path === path)),
      );
    }
  }
  expect(writtenArtifactVersions(tail, "release.html").map((artifact) => artifact.code)).toEqual([
    doc("First"),
    doc("Second"),
  ]);
  expect(latestWrittenArtifacts(tail).get("release.html")!.artifact.code).toBe(doc("First"));
});

test("a non-write tail update reuses the version list without revisiting historical rows", () => {
  let historicalReads = 0;
  const history = Array.from({ length: 10000 }, (_, index) => {
    const historical = row(write(`history-${index}`, "Recorded"));
    const items = historical.items;
    return Object.defineProperty(historical, "items", {
      get: () => {
        historicalReads += 1;
        return items;
      },
    });
  });
  const firstTail = row(write("streaming", "Pending", { status: "in_progress" }));
  const before = [...history, firstTail];
  const versions = writtenArtifactVersions(before, "release.html");
  expect(versions.map((artifact) => artifact.code)).toEqual([doc("Recorded")]);
  historicalReads = 0;
  const after = [...history, row(write("streaming", "Still pending", { status: "in_progress" }))];
  noteKeptPrefix(after, before, history.length, true);
  expect(writtenArtifactVersions(after, "release.html")).toBe(versions);
  expect(historicalReads).toBe(0);

  const finished = [...history, row(write("streaming", "Finished"))];
  noteKeptPrefix(finished, after, history.length, true);
  expect(writtenArtifactVersions(finished, "release.html").map((artifact) => artifact.code)).toEqual([
    doc("Recorded"),
    doc("Finished"),
  ]);
  expect(historicalReads).toBe(0);
});

test("a written artifact's version window reads only its bounded tail", () => {
  const versions = Array.from({ length: 10_000 }, (_, index) => ({
    kind: "html" as const,
    lang: "html",
    code: doc(String(index)),
    path: "release.html",
  }));
  let reads = 0;
  const tracked = new Proxy(versions, {
    get(target, key, receiver) {
      if (typeof key === "string" && /^\d+$/.test(key)) reads += 1;
      return Reflect.get(target, key, receiver);
    },
  });
  const visible = mergeArtifactVersions([], tracked);
  expect(visible).toEqual(versions.slice(-64));
  expect(reads).toBe(64);
  expect(mergeArtifactVersions([], versions.slice(0, 2))).toEqual(versions.slice(0, 2));
  expect(mergeArtifactVersions(versions, versions)).toBe(versions);
});
