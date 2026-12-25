// Session Info's Outputs lists the documents the chat's finished replies drew (outputsSectionModel.ts
// `outputArtifacts`), read again on every update that reaches the pane while a reply streams, and an
// open document's panel reads its versions on each update too (App.tsx `artifactVersionList`). Their
// cost per update must not grow with the chat's history: a finished reply's Markdown is parsed once,
// when its row first shows, never again for a later token. A cache keyed by reply text that emptied
// itself at 512 replies parsed every reply of a longer chat again on each update.
//
// A chat of N finished replies, each drawing a titled HTML document, then updates: the streaming reply
// grows, then it finishes. Parses per update stay the same at N = 10 as at N = 1,000.
import { afterAll, expect, mock, test } from "bun:test";
import type { AcpmuxActivity, AcpmuxRow } from "../model";
import * as markdown from "../conversation/markdownModel";

// mock.module replaces a module for the rest of the bun process: the real one goes back after this file.
const realMarkdown = { ...markdown };
afterAll(async () => {
  await mock.module("../conversation/markdownModel", () => realMarkdown);
});
const parses = { count: 0 };
await mock.module("../conversation/markdownModel", () => ({
  ...realMarkdown,
  parseMarkdown: (...args: Parameters<typeof markdown.parseMarkdown>) => {
    parses.count += 1;
    return realMarkdown.parseMarkdown(...args);
  },
}));
const { outputArtifacts } = await import("./outputsSectionModel");
const { artifactVersions, finishedReplyDocuments } = await import("../conversation/artifactVersions");

const reply = (
  n: number,
  text = `Here is page ${n}.\n\n\`\`\`html\n<title>Page ${n}</title><p>${n}</p>\n\`\`\`\n`,
): AcpmuxRow => ({
  id: `reply-${n}`,
  version: 1,
  at: n,
  kind: "assistant",
  text,
});
const streaming = (n: number, text: string): AcpmuxRow => ({ ...reply(n, text), streaming: true });

function updates(replies: number) {
  // A chat of its own: another chat's rows share none of the module's caches.
  const history = Array.from({ length: replies }, (_, n) => reply(n));
  const before = outputArtifacts([...history, streaming(replies, "Working on")]);
  parses.count = 0;
  const grown = outputArtifacts([...history, streaming(replies, "Working on it")]);
  const whileStreaming = parses.count;
  parses.count = 0;
  const finished = outputArtifacts([...history, reply(replies, "Done.")]);
  const onFinish = parses.count;
  return { before, grown, finished, whileStreaming, onFinish };
}

/// The document panel's version scan (App.tsx `artifactVersionList`), once per update while one is open.
function versionUpdate(replies: number) {
  const history = Array.from({ length: replies }, (_, n) => reply(n));
  const opened = outputArtifacts(history)[0]!.artifact;
  artifactVersions(finishedReplyDocuments([...history, streaming(replies, "Working")]), opened);
  parses.count = 0;
  const versions = artifactVersions(finishedReplyDocuments([...history, streaming(replies, "Working on")]), opened);
  return { versions, parses: parses.count, opened };
}

test("one streamed update parses no finished reply again, however long the chat", () => {
  const ten = updates(10);
  const thousand = updates(1000);
  console.log(
    `OUTPUTS-COST ${JSON.stringify({
      n10: { streaming: ten.whileStreaming, finish: ten.onFinish },
      n1000: { streaming: thousand.whileStreaming, finish: thousand.onFinish },
    })}`,
  );
  expect(thousand.before).toHaveLength(1000);
  expect(ten.grown).toBe(ten.before);
  expect(ten.finished).toBe(ten.before);
  expect(thousand.grown).toBe(thousand.before);
  expect(thousand.finished).toBe(thousand.before);
  expect(ten.whileStreaming, "parses for one streamed token, N = 10").toBe(0);
  expect(thousand.whileStreaming, "parses for one streamed token, N = 1,000").toBe(0);
  // The reply that finished is read once; no earlier one is.
  expect(ten.onFinish, "parses when a reply finishes, N = 10").toBe(1);
  expect(thousand.onFinish, "parses when a reply finishes, N = 1,000").toBe(1);
});

test("an open document's version scan parses no finished reply again, however long the chat", () => {
  const thousand = versionUpdate(1000);
  console.log(`VERSIONS-COST ${JSON.stringify({ n1000: thousand.parses })}`);
  expect(thousand.versions).toHaveLength(1);
  expect(thousand.versions[0]!.code).toBe(thousand.opened.code);
  expect(thousand.parses, "parses for an open document's versions, N = 1,000").toBe(0);
});

test("the combined list changes for each actual output change and preserves older snapshots", () => {
  type Tool = NonNullable<AcpmuxActivity["tool"]>;
  const call = (id: string, tool: Tool): AcpmuxRow => ({
    id,
    version: 1,
    at: 0,
    kind: "activity",
    items: [{ kind: "tool", text: "", tool }],
    toolCount: 1,
  });
  const history = [reply(1), reply(1)];
  const first = outputArtifacts(history);
  expect(first.map((item) => item.title)).toEqual(["Page 1"]);

  const rendered = call("render-row", {
    id: "render-call",
    title: "cmux.render",
    kind: "other",
    status: "completed",
    inputSummary: JSON.stringify({ html: "<title>Rendered</title><p>Result</p>" }),
    output: '{"rendered":true}',
  });
  const withRender = [...history, rendered];
  const second = outputArtifacts(withRender);
  expect(second).not.toBe(first);
  expect(second.map((item) => item.title)).toEqual(["Rendered", "Page 1"]);

  const written = call("write-row", {
    id: "write-call",
    title: "Write report.html",
    kind: "edit",
    status: "completed",
    diffs: [{ path: "report.html", newText: "<!doctype html><title>Written</title><p>Result</p>" }],
  });
  const third = outputArtifacts([...withRender, written]);
  expect(third).not.toBe(second);
  expect(third.map((item) => item.title)).toEqual(["Rendered", "Page 1", "Written"]);

  const completed = [...withRender, written, reply(2)];
  const fourth = outputArtifacts(completed);
  expect(fourth).not.toBe(third);
  expect(fourth.map((item) => item.title)).toEqual(["Rendered", "Page 1", "Page 2", "Written"]);
  expect(outputArtifacts(completed)).toBe(fourth);
  expect(first.map((item) => item.title)).toEqual(["Page 1"]);
  expect(second.map((item) => item.title)).toEqual(["Rendered", "Page 1"]);
  expect(third.map((item) => item.title)).toEqual(["Rendered", "Page 1", "Written"]);
});

test("interleaved chats with finished documents retain separate output lists", () => {
  const a = [reply(17)];
  const b = [reply(23)];
  const aOutputs = outputArtifacts(a);
  const bOutputs = outputArtifacts(b);
  expect(outputArtifacts([...a, streaming(18, "Working")])).toBe(aOutputs);
  expect(outputArtifacts([...b, streaming(24, "Working")])).toBe(bOutputs);
  expect(aOutputs.map((item) => item.title)).toEqual(["Page 17"]);
  expect(bOutputs.map((item) => item.title)).toEqual(["Page 23"]);
});

test("an unrelated token reads no historical artifact bodies in an already-open version group", () => {
  const history = Array.from({ length: 1000 }, (_, n) => reply(n));
  const docs = finishedReplyDocuments([...history, streaming(1000, "Working")]);
  const opened = { ...docs[999]!, code: docs[999]!.code + "\n", identity: "live" };
  let reads = 0;
  for (const artifact of docs) {
    const code = artifact.code;
    Object.defineProperty(artifact, "code", {
      configurable: true,
      enumerable: true,
      get: () => {
        reads += 1;
        return code;
      },
    });
  }
  const first = artifactVersions(docs, opened);
  expect(first).toHaveLength(2);
  expect(reads).toBeGreaterThanOrEqual(history.length);
  const updated = finishedReplyDocuments([...history, streaming(1000, "Working on it")]);
  expect(updated).toBe(docs);
  reads = 0;
  const second = artifactVersions(updated, opened);
  expect(reads).toBe(0);
  expect(second).toEqual(first);
  second.pop();
  expect(artifactVersions(updated, opened)).toEqual(first);
});

test("cached version grouping matches direct scans and invalidates for changed document lists", () => {
  const history = [
    reply(1, "\x60\x60\x60html\n<title>Report</title><p>First</p>\n\x60\x60\x60"),
    reply(2, "\x60\x60\x60html\n<title>Report</title><p>First</p>\n\x60\x60\x60"),
    reply(3, "\x60\x60\x60svg\n<svg><title>Report</title></svg>\n\x60\x60\x60"),
    reply(4, "\x60\x60\x60html\n<title>Report</title><p>Second</p>\n\x60\x60\x60"),
  ];
  const docs = finishedReplyDocuments(history);
  const live = { ...docs[0]!, code: "<title>Report</title><p>Live</p>", identity: "live" };
  for (const opened of [
    docs[0]!,
    docs[2]!,
    live,
    { ...live, identity: undefined },
    { ...live, code: "<p>Untitled</p>" },
  ]) {
    expect(artifactVersions(docs, opened)).toEqual(artifactVersions([...docs], opened));
    expect(artifactVersions(docs, opened)).toEqual(artifactVersions([...docs], opened));
  }
  expect(artifactVersions(docs, live)).toHaveLength(3);
  const updated = finishedReplyDocuments([
    ...history,
    reply(5, "\x60\x60\x60html\n<title>Report</title><p>Third</p>\n\x60\x60\x60"),
  ]);
  expect(artifactVersions(updated, live)).toHaveLength(4);
  expect(artifactVersions(docs, live)).toHaveLength(3);

  const direct = [...docs];
  expect(artifactVersions(direct, live)).toHaveLength(3);
  direct.push(updated.at(-1)!);
  expect(artifactVersions(direct, live)).toHaveLength(4);
});
