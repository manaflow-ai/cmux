import { expect, test } from "bun:test";
import {
  attachmentBlocks,
  attachmentSource,
  inlineToken,
  sourceOfFile,
  withSource,
  type ComposerAttachment,
} from "../attachments";
import { inlinePrompt, normalizePromptContentPart, restoreInline, stripFileDisplay } from "../inlinePrompt";
import { attachSources } from "./attachmentSources";

const chrome = { name: "Google Chrome", bundleId: "com.google.Chrome", site: "github.com" };

test("a source is only one the host could have made", () => {
  expect(attachmentSource(chrome)).toEqual(chrome);
  expect(attachmentSource({ name: " cmux " })).toEqual({ name: "cmux" });
  for (const bad of [
    undefined,
    null,
    "cmux",
    { name: "" },
    { name: "x".repeat(65) },
    { name: "A", bundleId: "no dots" },
    { name: "A", bundleId: 7 },
    { name: "A", site: "GitHub.com" },
    { name: "A", site: "a.com/path" },
  ])
    expect(attachmentSource(bad)).toBeUndefined();
});

test("each file gets the host's answer, and none from a host that does not know", async () => {
  const files = [new File(["a"], "a.png"), new File(["b"], "notes.txt")];
  const asked: unknown[] = [];
  const answer = await attachSources("paste", files, async (method, params) => {
    asked.push([method, params]);
    return { sources: [chrome, null] };
  });
  expect(asked).toEqual([["chat.attach.source", { kind: "paste", names: ["a.png", "notes.txt"] }]]);
  expect(answer).toEqual([chrome, undefined]);
  // An older host refuses the method; a malformed answer is none.
  expect(await attachSources("drop", files, () => Promise.reject(new Error("unsupported")))).toEqual([
    undefined,
    undefined,
  ]);
  expect(await attachSources("drop", files, async () => ({ sources: [chrome] }))).toEqual([undefined, undefined]);
  expect(await attachSources("drop", [], async () => ({ sources: [] }))).toEqual([]);
});

test("a file the page made keeps the source it was given", () => {
  const file = withSource(new File(["x"], "Screenshot.png"), { name: "cmux" });
  expect(sourceOfFile(file)).toEqual({ name: "cmux" });
  expect(sourceOfFile(new File(["x"], "other.png"))).toBeUndefined();
});

test("a chip's source goes with its prompt block, and comes back from acpmux's part", () => {
  const image: ComposerAttachment = {
    id: "1",
    kind: "image",
    name: "a.png",
    mimeType: "image/png",
    size: 1,
    data: "AQ==",
    source: chrome,
  };
  const plain: ComposerAttachment = {
    id: "2",
    kind: "image",
    name: "b.png",
    mimeType: "image/png",
    size: 1,
    data: "Ag==",
  };
  const file: ComposerAttachment = {
    id: "3",
    kind: "link",
    name: "notes.txt",
    mimeType: "text/plain",
    size: 4,
    path: "/tmp/notes.txt",
    source: { name: "Finder", bundleId: "com.apple.finder" },
  };
  // The source goes in the prompt's display metadata, never in a block's own _meta (which the
  // relay strips before acpmux).
  const blocks = [image, plain, file].flatMap(attachmentBlocks);
  for (const block of blocks) expect(block).not.toHaveProperty("_meta");
  expect(stripFileDisplay(blocks, [image, plain, file])).toEqual([
    { kind: "image", blockIndex: 0, source: chrome },
    { kind: "file", blockIndex: 2, name: "notes.txt", mimeType: "text/plain", size: 4, source: file.source },
  ]);
  expect(inlinePrompt(`see ${inlineToken(image.id)}`, [image])?.display).toEqual([
    { kind: "image", blockIndex: 1, name: "a.png", mimeType: "image/png", size: 1, source: chrome },
  ]);
  expect(normalizePromptContentPart({ kind: "image", id: "x", mimeType: "image/png", source: chrome })).toMatchObject({
    source: chrome,
  });
  expect(normalizePromptContentPart({ kind: "file", name: "a", source: { name: "" } })).not.toHaveProperty("source");
});

test("strip mode keeps video sources and consumes duplicate image occurrences", () => {
  const first: ComposerAttachment = {
    id: "first",
    kind: "image",
    name: "same.png",
    mimeType: "image/png",
    size: 1,
    data: "AQ==",
    // This occurrence has no source; the following identical image must keep its own attribution.
  };
  const video: ComposerAttachment = {
    id: "video",
    kind: "link",
    name: "clip.mp4",
    mimeType: "video/mp4",
    size: 12,
    path: "/tmp/clip.mp4",
    source: { name: "QuickTime Player", bundleId: "com.apple.QuickTimePlayerX" },
  };
  const second: ComposerAttachment = { ...first, id: "second", source: { name: "Finder" } };
  const blocks = [first, video, second].flatMap(attachmentBlocks);
  expect(stripFileDisplay(blocks, [first, video, second])).toEqual([
    {
      kind: "file",
      blockIndex: 1,
      name: "clip.mp4",
      mimeType: "video/mp4",
      size: 12,
      source: video.source,
    },
    { kind: "image", blockIndex: 2, source: second.source },
  ]);
});

test("Edit and Retry put a sent attachment back with its source", async () => {
  const restored = await restoreInline(
    {
      id: "p",
      version: 1,
      at: 1,
      kind: "user",
      inlineParts: [
        { kind: "image", id: "img", mimeType: "image/png", name: "a.png", source: chrome },
        { kind: "file", name: "notes.txt", uri: "file:///tmp/notes.txt", source: { name: "Finder" } },
      ],
    },
    "",
    async () => ({ mimeType: "image/png", data: "AQ==" }),
  );
  expect(restored.attachments.map((chip) => chip.source)).toEqual([chrome, { name: "Finder" }]);
});
