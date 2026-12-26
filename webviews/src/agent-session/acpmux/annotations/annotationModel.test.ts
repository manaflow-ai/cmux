// l10n-allow-file: test fixtures.
// Response annotations (annotationModel.ts): the draft per chat, the block the send puts before the
// person's words, and the bubble's read of it.
import { afterAll, expect, test } from "bun:test";
import {
  DIRECTIVE_RE,
  MAX_ANNOTATION_ATTACHMENT_CHARS,
  MAX_ANNOTATION_ATTACHMENTS,
  addAnnotation,
  addAnnotationAttachments,
  annotationAttachmentName,
  attachmentChars,
  removeAnnotationAttachment,
  annotationDraft,
  applyViewerAnnotation,
  viewerAnnotationChange,
  viewerAnnotations,
  annotationsBlock,
  annotationTag,
  clearAnnotations,
  flushAnnotationDrafts,
  openAnnotationEditor,
  parseAnnotatedPrompt,
  removeAnnotation,
  resetAnnotationStore,
  sentAnnotation,
  rememberSentAnnotations,
  markAnnotationAnswered,
  numberedAnnotations,
  trackSentAnnotations,
  setAnnotationComment,
  withAnnotations,
  withoutAnnotationsBlock,
  withoutAnnotationsRow,
  withRequest,
  type ResponseAnnotation,
  withinDraftCap,
  annotationFilesReading,
  annotationReadsSettled,
  beginAnnotationRead,
  filesTooLargeForMessage,
} from "./annotationModel";
import { toolMentionsIn } from "../toolMentions";

afterAll(resetAnnotationStore);

const source = { messageId: "row-1", startOffset: 4, endOffset: 12 };

test("a new annotation has no comment and opens its editor in create mode", () => {
  const id = addAnnotation("chat-a", "  some text  ", source);
  const draft = annotationDraft("chat-a");
  expect(draft.annotations).toEqual([{ id, text: "some text", source }]);
  expect(draft.editing).toEqual({ id, mode: "create" });
  clearAnnotations("chat-a");
});

test("a comment is trimmed, and an empty one drops the key", () => {
  const id = addAnnotation("chat-b", "text", source);
  setAnnotationComment("chat-b", id, "  fix this  ");
  expect(annotationDraft("chat-b").annotations[0]!.annotation).toBe("fix this");
  setAnnotationComment("chat-b", id, "   ");
  expect("annotation" in annotationDraft("chat-b").annotations[0]!).toBe(false);
  clearAnnotations("chat-b");
});

test("removing the edited annotation closes the editor; clearing by ids keeps the rest", () => {
  const first = addAnnotation("chat-c", "one", source);
  const second = addAnnotation("chat-c", "two", source);
  openAnnotationEditor("chat-c", { id: second, mode: "edit" });
  removeAnnotation("chat-c", second);
  expect(annotationDraft("chat-c").editing).toBeUndefined();
  const third = addAnnotation("chat-c", "three", source);
  clearAnnotations("chat-c", new Set([first]));
  expect(annotationDraft("chat-c").annotations.map((item) => item.id)).toEqual([third]);
  clearAnnotations("chat-c");
  expect(annotationDraft("chat-c").annotations).toEqual([]);
});

test("drafts are per chat", () => {
  addAnnotation("chat-d", "here", source);
  expect(annotationDraft("chat-e").annotations).toEqual([]);
  clearAnnotations("chat-d");
});

const sent: ResponseAnnotation[] = [
  { id: "a1", text: "first line\nsecond", annotation: "make it shorter", source },
  { id: "a2", text: "other", source: { messageId: "row-2", startOffset: 0, endOffset: 5 } },
];

test("the prompt puts the block before the person's words, under a request heading", () => {
  const prompt = withAnnotations("please fix", sent);
  expect(prompt.startsWith("\n# Response annotations:\n")).toBe(true);
  expect(prompt).toContain("<response-annotations>\n[");
  expect(prompt).toContain('`:cmux-annotation{index="N" id="ID"}`');
  expect(prompt.endsWith("\n</response-annotations>\n\n## My request:\nplease fix")).toBe(true);
  expect(withAnnotations("plain", [])).toBe("plain");
  expect(annotationsBlock([])).toBe("");
});

test("the bubble reads the annotations and the words back, also without the leading newline", () => {
  const prompt = withAnnotations("please fix\nboth", sent);
  for (const text of [prompt, prompt.slice(1)]) {
    const parsed = parseAnnotatedPrompt(text);
    expect(parsed?.annotations).toEqual(sent.map((item, index) => ({ ...item, number: index + 1 })));
    expect(parsed?.request).toBe("please fix\nboth");
  }
  expect(withoutAnnotationsBlock(withAnnotations("", sent))).toBe("");
  expect(parseAnnotatedPrompt("just words")).toBeUndefined();
  expect(withoutAnnotationsBlock("# Response annotations:\nbroken")).toBe("# Response annotations:\nbroken");
});

test("a sent row loses the block from its text and text parts", () => {
  const text = withAnnotations("words", sent);
  const row = withoutAnnotationsRow({ text, inlineParts: [{ kind: "text", text }, { kind: "image" }] });
  expect(row.text).toBe("words");
  expect(row.inlineParts).toEqual([{ kind: "text", text: "words" }, { kind: "image" }]);
  const plain = { text: "words" };
  expect(withoutAnnotationsRow(plain)).toBe(plain);
});

test("a reply's marker finds its annotation by id, else by its place in the latest list", () => {
  rememberSentAnnotations(sent);
  expect(sentAnnotation(9, "a2")?.text).toBe("other");
  expect(sentAnnotation(1, "unknown")).toBeUndefined();
  expect(sentAnnotation(1)?.id).toBe("a1");
  expect(sentAnnotation(3)).toBeUndefined();
  const found = [...'see :cmux-annotation{index="2" id="a2"} and :cmux-annotation{index="1"}'.matchAll(DIRECTIVE_RE)];
  expect(found.map((match): (string | undefined)[] => [match[1], match[2]])).toEqual([
    ["2", "a2"],
    ["1", undefined],
  ]);
  expect([...':cmux-annotation{index="0"}'.matchAll(DIRECTIVE_RE)]).toEqual([]);
});

test("pending annotations keep one running number across sends and reset when cited", () => {
  resetAnnotationStore();
  const first: ResponseAnnotation = { id: "pending-1", text: "first", source };
  const second: ResponseAnnotation = { id: "pending-2", text: "second", source };
  const third: ResponseAnnotation = { id: "pending-3", text: "third", source };
  trackSentAnnotations("numbered-chat", [first]);
  expect(numberedAnnotations([second], "numbered-chat").map((item) => item.number)).toEqual([2]);
  trackSentAnnotations("numbered-chat", [second]);
  expect(numberedAnnotations([third], "numbered-chat").map((item) => item.number)).toEqual([3]);
  markAnnotationAnswered(1, "pending-1");
  expect(numberedAnnotations([second, third], "numbered-chat").map((item) => item.number)).toEqual([2, 3]);
  expect(annotationsBlock([third], "numbered-chat")).toContain('"index":3');
  markAnnotationAnswered(2, "pending-2");
  expect(numberedAnnotations([third], "numbered-chat").map((item) => item.number)).toEqual([1]);
  resetAnnotationStore();
});

test("sent rows keep their original numbers while the next pending sequence resets", () => {
  resetAnnotationStore();
  const first: ResponseAnnotation = { id: "sent-1", text: "first", source };
  const second: ResponseAnnotation = { id: "sent-2", text: "second", source };
  const third: ResponseAnnotation = { id: "sent-3", text: "third", source };
  const next: ResponseAnnotation = { id: "sent-next", text: "next", source };
  trackSentAnnotations("sent-chat", [first]);
  trackSentAnnotations("sent-chat", [second]);
  trackSentAnnotations("sent-chat", [third]);
  expect(numberedAnnotations([first, second, third], "sent-chat", false).map((item) => item.number)).toEqual([1, 2, 3]);
  markAnnotationAnswered(1, first.id);
  markAnnotationAnswered(2, second.id);
  markAnnotationAnswered(3, third.id);
  trackSentAnnotations("sent-chat", [next]);
  expect(numberedAnnotations([first, second, third], "sent-chat", false).map((item) => item.number)).toEqual([1, 2, 3]);
  expect(numberedAnnotations([next], "sent-chat", false).map((item) => item.number)).toEqual([1]);
  resetAnnotationStore();
});

test("the prompt carries its running index for the agent", () => {
  resetAnnotationStore();
  const first: ResponseAnnotation = { id: "prompt-1", text: "first", source };
  const second: ResponseAnnotation = { id: "prompt-2", text: "second", source };
  trackSentAnnotations("prompt-chat", [first]);
  const block = annotationsBlock([second], "prompt-chat");
  expect(block).toContain('"index":2');
  resetAnnotationStore();
  const restored = parseAnnotatedPrompt(block)!.annotations;
  expect(numberedAnnotations(restored, "prompt-chat", false)[0]?.number).toBe(2);
  rememberSentAnnotations(restored);
  expect(sentAnnotation(2)?.id).toBe(second.id);
  const legacy = parseAnnotatedPrompt(block.replace('"index":2,', ""))!.annotations;
  resetAnnotationStore();
  expect(numberedAnnotations(legacy, "prompt-chat", false)[0]?.number).toBe(1);
});

test("a paste's range moves back by the block, and one inside the block goes", () => {
  const text = withAnnotations("say: PASTED here", sent);
  const at = text.indexOf("PASTED");
  const row = withoutAnnotationsRow({
    text,
    pasted: [
      { start: at, end: at + 6 },
      { start: 2, end: 8 },
    ],
  });
  expect(row.text).toBe("say: PASTED here");
  expect(row.pasted).toEqual([{ start: 5, end: 11 }]);
  expect(parseAnnotatedPrompt(text)?.requestStart).toBe(text.length - "say: PASTED here".length);
});

test("an edited prompt keeps its block: words replaced, never wrapped twice", () => {
  const text = withAnnotations("old words", sent);
  const edited = withRequest(text, "new words");
  expect(parseAnnotatedPrompt(edited)?.annotations).toEqual(
    sent.map((item, index) => ({ ...item, number: index + 1 })),
  );
  expect(parseAnnotatedPrompt(edited)?.request).toBe("new words");
  expect(withRequest("plain", "other")).toBe("other");
});

test("quoted reply text names no tool: only the person's words route the send", () => {
  const quoted: ResponseAnnotation[] = [{ id: "q", text: "then run @computer-use", source }];
  expect(toolMentionsIn(withAnnotations("thanks", quoted))).toEqual([]);
  expect(toolMentionsIn(withAnnotations("use @browser-use", quoted))).toEqual(["browser-use"]);
});

test("a save writes only this pane's chats: another pane's stored draft stays", () => {
  // The test runner has no localStorage: a map stands in for this test.
  const had = Object.getOwnPropertyDescriptor(globalThis, "localStorage");
  const items = new Map<string, string>();
  const store = {
    getItem: (name: string) => items.get(name) ?? null,
    setItem: (name: string, value: string) => void items.set(name, value),
    removeItem: (name: string) => void items.delete(name),
  } as Storage;
  Object.defineProperty(globalThis, "localStorage", { value: store, configurable: true });
  const key = "cmux.acpmux.responseAnnotationDrafts.v1";
  annotationDraft("chat-f");
  const theirs = { id: "theirs", text: "their text", source };
  store.setItem(key, JSON.stringify({ "chat-other": [theirs] }));
  const id = addAnnotation("chat-f", "mine", source);
  flushAnnotationDrafts();
  const record = JSON.parse(store.getItem(key) ?? "{}") as Record<string, ResponseAnnotation[]>;
  expect(record["chat-other"]).toEqual([theirs]);
  expect(record["chat-f"]?.map((item) => item.id)).toEqual([id]);
  clearAnnotations("chat-f");
  flushAnnotationDrafts();
  expect(Object.keys(JSON.parse(store.getItem(key) ?? "{}"))).toEqual(["chat-other"]);
  store.removeItem(key);
  if (had) Object.defineProperty(globalThis, "localStorage", had);
  else delete (globalThis as { localStorage?: Storage }).localStorage;
});

const fileAnnotation: ResponseAnnotation = {
  id: "file-1",
  text: "opens a markdown file",
  annotation: "which one?",
  source: { messageId: "file:/repo/README.md", startOffset: 30, endOffset: 51 },
  where: { kind: "file", path: "/repo/README.md", startLine: 3, endLine: 4 },
};

test("a viewer's put adds its annotation, a second put replaces it in place, remove drops it", () => {
  const reply = addAnnotation("chat-v", "reply words", source);
  applyViewerAnnotation("chat-v", { op: "put", annotation: fileAnnotation });
  applyViewerAnnotation("chat-v", { op: "put", annotation: { ...fileAnnotation, annotation: "this one" } });
  const draft = annotationDraft("chat-v");
  expect(draft.annotations.map((item) => item.id)).toEqual([reply, "file-1"]);
  expect(draft.annotations[1]?.annotation).toBe("this one");
  // A viewer's marker shows the annotation's number in the whole draft, the one the agent reads.
  expect(viewerAnnotations(draft).map((item) => [item.id, item.number])).toEqual([["file-1", 2]]);
  applyViewerAnnotation("chat-v", { op: "remove", id: "file-1" });
  expect(annotationDraft("chat-v").annotations.map((item) => item.id)).toEqual([reply]);
  clearAnnotations("chat-v");
});

test("a host change parses only a viewer's annotation", () => {
  expect(viewerAnnotationChange({ op: "put", annotation: fileAnnotation })).toEqual({
    op: "put",
    annotation: fileAnnotation,
  });
  // A reply's annotation (no `where`) never comes from a viewer.
  const { where: _, ...reply } = fileAnnotation;
  expect(viewerAnnotationChange({ op: "put", annotation: reply })).toBeUndefined();
  expect(viewerAnnotationChange({ op: "remove", id: "file-1" })).toEqual({ op: "remove", id: "file-1" });
  expect(viewerAnnotationChange({ op: "remove" })).toBeUndefined();
  expect(viewerAnnotationChange({ op: "drop", id: "file-1" })).toBeUndefined();
});

// The browser dock's Send (Lucas, 2026-12-06): every pick in one message, the last one's send
// naming the others the host put just before.
test("a send keeps the ids it goes with, and only strings", () => {
  expect(viewerAnnotationChange({ op: "send", annotation: fileAnnotation, with: ["a", 3, "", "b"] })).toEqual({
    op: "send",
    annotation: fileAnnotation,
    with: ["a", "b"],
  });
  expect(viewerAnnotationChange({ op: "send", annotation: fileAnnotation })).toEqual({
    op: "send",
    annotation: fileAnnotation,
  });
  expect(viewerAnnotationChange({ op: "put", annotation: fileAnnotation, with: ["a"] })).toEqual({
    op: "put",
    annotation: fileAnnotation,
  });
});

test("the block names a file annotation's file and lines, and its parse keeps where it was made", () => {
  const block = annotationsBlock([fileAnnotation]);
  expect(block).toContain('"file":"/repo/README.md","lines":"3-4"');
  const parsed = parseAnnotatedPrompt(withAnnotations("fix it", [fileAnnotation]));
  expect(parsed?.annotations).toEqual([{ ...fileAnnotation, number: 1 }]);
  expect(parsed?.request).toBe("fix it");
});

const diffAnnotation: ResponseAnnotation = {
  id: "diff-1",
  text: "let retries = 3",
  annotation: "from config",
  source: { messageId: "diff:/repo/src/a.ts", startOffset: 0, endOffset: 15 },
  where: { kind: "diff", root: "/repo", path: "/repo/src/a.ts", side: "deletions", startLine: 7, endLine: 8 },
};

test("a diff annotation names its file, lines and side, and its parse keeps where it was made", () => {
  const block = annotationsBlock([diffAnnotation]);
  expect(block).toContain('"file":"/repo/src/a.ts","lines":"7-8","side":"old"');
  expect(parseAnnotatedPrompt(withAnnotations("fix it", [diffAnnotation]))?.annotations).toEqual([
    { ...diffAnnotation, number: 1 },
  ]);
  // A diff place with no side or no root is no viewer's annotation.
  const { side: _, ...noSide } = diffAnnotation.where as Record<string, unknown>;
  expect(viewerAnnotationChange({ op: "put", annotation: { ...diffAnnotation, where: noSide } })).toBeUndefined();
  const noRoot = { ...diffAnnotation.where, root: "" };
  expect(viewerAnnotationChange({ op: "put", annotation: { ...diffAnnotation, where: noRoot } })).toBeUndefined();
});

const browserPick: ResponseAnnotation = {
  id: "design-1",
  text: "Sign in",
  annotation: "make it primary",
  source: { messageId: "browser:tab-a", startOffset: 0, endOffset: 0 },
  where: {
    kind: "browser",
    tab: "tab-a",
    url: "https://example.com/",
    selector: "#login",
    details: "Element: <button>",
  },
};

test("a browser pick names its page and element, and its parse keeps where it was made", () => {
  const block = annotationsBlock([browserPick]);
  expect(block).toContain('"page":"https://example.com/"');
  expect(block).toContain('"details":"Element: <button>"');
  expect(parseAnnotatedPrompt(withAnnotations("fix it", [browserPick]))?.annotations).toEqual([
    { ...browserPick, number: 1 },
  ]);
  expect(viewerAnnotationChange({ op: "put", annotation: browserPick })).toEqual({
    op: "put",
    annotation: browserPick,
  });
  // A pick with no tab or no selector is no viewer's annotation.
  const noTab = { ...browserPick.where, tab: "" };
  expect(viewerAnnotationChange({ op: "put", annotation: { ...browserPick, where: noTab } })).toBeUndefined();
});

test("a pick's crop stays in the chat: kept by the parse, left out of the block and of the viewers' list", () => {
  const withShot: ResponseAnnotation = { ...browserPick, image: { mimeType: "image/png", data: "iVBORw0KGgo=" } };
  expect(viewerAnnotationChange({ op: "put", annotation: withShot })).toEqual({ op: "put", annotation: withShot });
  expect(annotationsBlock([withShot])).not.toContain("iVBORw0KGgo=");
  applyViewerAnnotation("chat-shot", { op: "put", annotation: withShot });
  expect(viewerAnnotations(annotationDraft("chat-shot"))[0]).not.toHaveProperty("image");
  clearAnnotations("chat-shot");
  // Another type, or a crop past the limit, is dropped; the annotation stays.
  const gif = { ...browserPick, image: { mimeType: "image/gif", data: "R0lG" } };
  expect(viewerAnnotationChange({ op: "put", annotation: gif })).toEqual({ op: "put", annotation: browserPick });
});

test("the list tags a browser pick by its selector and a file or a diff by its name and lines", () => {
  const browser = { kind: "browser", tab: "t", url: "https://example.com/", selector: "h1" } as const;
  expect(annotationTag({ where: browser })).toBe("h1");
  expect(annotationTag({ where: { kind: "file", path: "/docs/a.md" } })).toBe("a.md");
  expect(annotationTag({ where: { kind: "file", path: "/docs/a.md", startLine: 4, endLine: 4 } })).toBe("a.md:4");
  const diff = { kind: "diff", root: "/r", path: "src/b.ts", side: "additions", startLine: 4, endLine: 6 } as const;
  expect(annotationTag({ where: diff })).toBe("b.ts:4-6");
  expect(annotationTag({})).toBeNull();
});

// Files on a comment (Leo, 2026-12-12: "i also think attachment support for the annotations should be
// doable; just make sure you guys review it so that it doesnt cause a weird crash or erroneous//
// unexpected behaviour with data/state/rendering").
const png = (id: string, data = "iVBORw0KGgo=") =>
  ({ id, kind: "image", name: `${id}.png`, mimeType: "image/png", size: 8, data }) as const;
const note = (id: string, text = "hello") =>
  ({ id, kind: "text", name: `${id}.txt`, mimeType: "text/plain", size: text.length, text }) as const;

test("files go on their comment, in order, and a removed one leaves the rest", () => {
  const id = addAnnotation("chat-files", "text", source);
  expect(addAnnotationAttachments("chat-files", id, [png("a"), note("b")])).toMatchObject({
    added: 2,
    refused: [],
    reasons: [],
  });
  expect(annotationDraft("chat-files").annotations[0]!.attachments?.map((file) => file.id)).toEqual(["a", "b"]);
  removeAnnotationAttachment("chat-files", id, "a");
  expect(annotationDraft("chat-files").annotations[0]!.attachments?.map((file) => file.id)).toEqual(["b"]);
  removeAnnotationAttachment("chat-files", id, "b");
  expect("attachments" in annotationDraft("chat-files").annotations[0]!).toBe(false);
  // An unknown file or annotation changes nothing.
  const before = annotationDraft("chat-files");
  removeAnnotationAttachment("chat-files", id, "gone");
  removeAnnotationAttachment("chat-files", "gone", "b");
  expect(annotationDraft("chat-files")).toBe(before);
  clearAnnotations("chat-files");
});

test("a comment keeps at most ten files and refuses the same file twice", () => {
  const id = addAnnotation("chat-many", "text", source);
  const twelve = Array.from({ length: 12 }, (_, index) => note(`n${index}`));
  const { added, refused } = addAnnotationAttachments("chat-many", id, twelve);
  expect(added).toBe(MAX_ANNOTATION_ATTACHMENTS);
  expect(refused).toEqual(["n10.txt", "n11.txt"]);
  // Each refusal has its own cause: the limit here, a duplicate below.
  removeAnnotationAttachment("chat-many", id, "n0");
  expect(addAnnotationAttachments("chat-many", id, [note("n1"), note("n12")])).toMatchObject({
    added: 1,
    refused: ["n1.txt"],
    reasons: ["duplicate"],
  });
  expect(
    addAnnotationAttachments(
      "chat-many",
      id,
      Array.from({ length: 12 }, (_, i) => note(`z${i}`)),
    ).reasons,
  ).toEqual(Array.from({ length: 12 }, () => "limit"));
  clearAnnotations("chat-many");
});

test("the files of the whole draft stay within its size cap; a big file is refused, not truncated", () => {
  const first = addAnnotation("chat-big", "one", source);
  const second = addAnnotation("chat-big", "two", source);
  const half = "A".repeat(MAX_ANNOTATION_ATTACHMENT_CHARS / 2);
  expect(addAnnotationAttachments("chat-big", first, [png("p1", half)]).added).toBe(1);
  // The other annotation's files count: one more half plus a byte is past the cap.
  expect(addAnnotationAttachments("chat-big", second, [png("p2", `${half}A`)])).toMatchObject({
    added: 0,
    refused: ["p2.png"],
    reasons: ["size"],
  });
  expect(addAnnotationAttachments("chat-big", second, [png("p3", half)]).added).toBe(1);
  expect(attachmentChars(png("x", "abcd"))).toBe(4);
  clearAnnotations("chat-big");
});

test("files read for an annotation removed meanwhile go nowhere", () => {
  const id = addAnnotation("chat-gone", "text", source);
  removeAnnotation("chat-gone", id);
  expect(addAnnotationAttachments("chat-gone", id, [png("late")])).toMatchObject({
    added: 0,
    refused: ["late.png"],
    reasons: ["gone"],
  });
  expect(annotationDraft("chat-gone").annotations).toEqual([]);
});

test("stored files come back checked: a broken one is dropped, its annotation stays", () => {
  const stored = {
    id: "s1",
    text: "text",
    source,
    where: fileAnnotation.where,
    attachments: [
      png("ok"),
      note("words"),
      { id: "no-bytes", kind: "image", name: "x.png", mimeType: "image/png", size: 1 },
      { id: "no-text", kind: "text", name: "x.txt", mimeType: "text/plain", size: 1 },
      { id: "", kind: "image", name: "x.png", mimeType: "image/png", data: "AA" },
      { id: "odd", kind: "audio", name: "x.wav", mimeType: "audio/wav", data: "AA" },
      { ...png("nan"), size: Number.NaN },
      "not a file",
      null,
    ],
  };
  const change = viewerAnnotationChange({ op: "put", annotation: stored });
  expect(change?.op).toBe("put");
  const back = change?.op === "put" ? change.annotation : undefined;
  expect(back?.attachments?.map((file) => file.id)).toEqual(["ok", "words", "nan"]);
  expect(back?.attachments?.[2]?.size).toBe(0);
  // Not an array: no files, the annotation stays.
  const odd = viewerAnnotationChange({ op: "put", annotation: { ...stored, attachments: "x" } });
  expect(odd?.op === "put" ? odd.annotation : undefined).toEqual({
    id: "s1",
    text: "text",
    source,
    where: fileAnnotation.where,
  });
});

test("the block names each file as it goes, never its bytes; viewers never see the files", () => {
  const one: ResponseAnnotation = { id: "b1", text: "one", source };
  const two: ResponseAnnotation = {
    id: "b2",
    text: "two",
    source,
    attachments: [png("f", "SECRETBYTES"), note("g", "SECRETTEXT")],
  };
  const block = annotationsBlock([one, two]);
  expect(block).toContain('"attachments":["Annotation 2 - f.png","Annotation 2 - g.txt"]');
  expect(block).not.toContain("SECRETBYTES");
  expect(block).not.toContain("SECRETTEXT");
  expect(annotationAttachmentName(3, "plan.pdf")).toBe("Annotation 3 - plan.pdf");
  // The block's names parse back to no files (the bytes went as their own blocks).
  expect(parseAnnotatedPrompt(block)?.annotations[1]).toEqual({ id: "b2", text: "two", source, number: 2 });
  applyViewerAnnotation("chat-view", { op: "put", annotation: { ...two, where: fileAnnotation.where } });
  expect(viewerAnnotations(annotationDraft("chat-view"))[0]).not.toHaveProperty("attachments");
  clearAnnotations("chat-view");
});

test("files survive a reload; storage too full for them keeps the words", () => {
  const had = Object.getOwnPropertyDescriptor(globalThis, "localStorage");
  const items = new Map<string, string>();
  let roomy = true;
  const store = {
    getItem: (name: string) => items.get(name) ?? null,
    setItem: (name: string, value: string) => {
      if (!roomy && value.includes("iVBORw0KGgo=")) throw new Error("QuotaExceededError");
      items.set(name, value);
    },
    removeItem: (name: string) => void items.delete(name),
  } as Storage;
  Object.defineProperty(globalThis, "localStorage", { value: store, configurable: true });
  const key = "cmux.acpmux.responseAnnotationDrafts.v1";
  annotationDraft("chat-keep");
  const id = addAnnotation("chat-keep", "kept", source);
  setAnnotationComment("chat-keep", id, "why");
  addAnnotationAttachments("chat-keep", id, [png("k"), note("t")]);
  flushAnnotationDrafts();
  const saved = JSON.parse(store.getItem(key) ?? "{}") as Record<string, ResponseAnnotation[]>;
  expect(saved["chat-keep"]?.[0]?.attachments?.map((file) => file.id)).toEqual(["k", "t"]);
  roomy = false;
  addAnnotationAttachments("chat-keep", id, [png("k2")]);
  flushAnnotationDrafts();
  const words = JSON.parse(store.getItem(key) ?? "{}") as Record<string, unknown[]>;
  expect(words["chat-keep"]?.[0]).toEqual({ id, text: "kept", annotation: "why", source, bytesDropped: true });
  // Another pane hears that words-only write: the files it holds for the chat stay (nobody removed them).
  resetAnnotationStore();
  items.set(key, JSON.stringify({ "chat-keep": [{ id, text: "kept", source, attachments: [png("k"), note("t")] }] }));
  expect(annotationDraft("chat-keep").annotations[0]?.attachments?.map((file) => file.id)).toEqual(["k", "t"]);
  const hear = (newValue: string) =>
    globalThis.dispatchEvent(Object.assign(new Event("storage"), { key, newValue }) as Event);
  hear(JSON.stringify(words));
  expect(annotationDraft("chat-keep").annotations[0]?.annotation).toBe("why");
  expect(annotationDraft("chat-keep").annotations[0]?.attachments?.map((file) => file.id)).toEqual(["k", "t"]);
  // A write that removed them (no mark): they go.
  hear(JSON.stringify({ "chat-keep": [{ id, text: "kept", annotation: "why", source }] }));
  expect(annotationDraft("chat-keep").annotations[0]?.attachments).toBeUndefined();
  clearAnnotations("chat-keep");
  flushAnnotationDrafts();
  store.removeItem(key);
  if (had) Object.defineProperty(globalThis, "localStorage", had);
  else delete (globalThis as { localStorage?: Storage }).localStorage;
});

test("a failed storage flush is retried without another draft mutation", () => {
  const had = Object.getOwnPropertyDescriptor(globalThis, "localStorage");
  const items = new Map<string, string>();
  let failures = 2;
  const store = {
    getItem: (name: string) => items.get(name) ?? null,
    setItem: (name: string, value: string) => {
      if (failures > 0) {
        failures--;
        throw new Error("Storage unavailable");
      }
      items.set(name, value);
    },
    removeItem: (name: string) => void items.delete(name),
  } as Storage;
  Object.defineProperty(globalThis, "localStorage", { value: store, configurable: true });
  const key = "cmux.acpmux.responseAnnotationDrafts.v1";
  resetAnnotationStore();
  try {
    addAnnotation("chat-retry", "retry me", source);
    flushAnnotationDrafts();
    expect(items.has(key)).toBe(false);

    flushAnnotationDrafts();
    const saved = JSON.parse(items.get(key) ?? "{}") as Record<string, ResponseAnnotation[]>;
    expect(saved["chat-retry"]?.[0]?.text).toBe("retry me");
  } finally {
    resetAnnotationStore();
    if (had) Object.defineProperty(globalThis, "localStorage", had);
    else delete (globalThis as { localStorage?: Storage }).localStorage;
  }
});

test("a loaded draft keeps its files within the draft-wide cap, first come first kept", () => {
  const half = "A".repeat(MAX_ANNOTATION_ATTACHMENT_CHARS / 2);
  const list: ResponseAnnotation[] = [
    { id: "l1", text: "one", source, attachments: [png("a", half)] },
    { id: "l2", text: "two", source, attachments: [png("b", half), png("c", "A")] },
    { id: "l3", text: "three", source },
  ];
  const capped = withinDraftCap(list);
  expect(capped.map((item) => item.attachments?.map((file) => file.id))).toEqual([["a"], ["b"], undefined]);
  const small: ResponseAnnotation[] = [{ id: "s", text: "s", source, attachments: [png("x")] }];
  expect(withinDraftCap(small)).toBe(small);
});

test("a viewer's put of an annotation keeps the files the chat holds for it", () => {
  applyViewerAnnotation("chat-vfiles", { op: "put", annotation: fileAnnotation });
  addAnnotationAttachments("chat-vfiles", fileAnnotation.id, [png("v")]);
  applyViewerAnnotation("chat-vfiles", { op: "put", annotation: { ...fileAnnotation, annotation: "edited" } });
  const item = annotationDraft("chat-vfiles").annotations[0]!;
  expect(item.annotation).toBe("edited");
  expect(item.attachments?.map((file) => file.id)).toEqual(["v"]);
  clearAnnotations("chat-vfiles");
});

test("another chat's words-only mark survives this pane's save; a record past the storage budget is words-only", () => {
  const had = Object.getOwnPropertyDescriptor(globalThis, "localStorage");
  const items = new Map<string, string>();
  const store = {
    getItem: (name: string) => items.get(name) ?? null,
    setItem: (name: string, value: string) => void items.set(name, value),
    removeItem: (name: string) => void items.delete(name),
  } as Storage;
  Object.defineProperty(globalThis, "localStorage", { value: store, configurable: true });
  const key = "cmux.acpmux.responseAnnotationDrafts.v1";
  resetAnnotationStore();
  // Another pane's full storage left chat-other words-only, marked.
  items.set(key, JSON.stringify({ "chat-other": [{ id: "o1", text: "kept", source, bytesDropped: true }] }));
  annotationDraft("chat-mine");
  addAnnotation("chat-mine", "mine", source);
  flushAnnotationDrafts();
  const saved = JSON.parse(store.getItem(key) ?? "{}") as Record<string, Record<string, unknown>[]>;
  expect(saved["chat-other"]?.[0]?.bytesDropped).toBe(true);
  expect(saved["chat-mine"]?.[0]?.bytesDropped).toBeUndefined();
  // Files past what storage holds (about 5 MB): the words are written, marked, the files stay in memory.
  const id = addAnnotation("chat-mine", "big", source);
  addAnnotationAttachments("chat-mine", id, [png("b1", "A".repeat(4_500_000))]);
  flushAnnotationDrafts();
  const words = JSON.parse(store.getItem(key) ?? "{}") as Record<string, Record<string, unknown>[]>;
  const big = words["chat-mine"]?.find((item) => item.id === id);
  expect(big?.bytesDropped).toBe(true);
  expect(big?.attachments).toBeUndefined();
  expect(annotationDraft("chat-mine").annotations.find((item) => item.id === id)?.attachments?.length).toBe(1);
  clearAnnotations("chat-mine");
  flushAnnotationDrafts();
  store.removeItem(key);
  if (had) Object.defineProperty(globalThis, "localStorage", had);
  else delete (globalThis as { localStorage?: Storage }).localStorage;
});

function fakeStorage(limit = Infinity) {
  const items = new Map<string, string>();
  const store = {
    getItem: (name: string) => items.get(name) ?? null,
    setItem: (name: string, value: string) => {
      if (value.length > limit) throw new Error("QuotaExceededError");
      items.set(name, value);
    },
    removeItem: (name: string) => void items.delete(name),
  } as Storage;
  const had = Object.getOwnPropertyDescriptor(globalThis, "localStorage");
  Object.defineProperty(globalThis, "localStorage", { value: store, configurable: true });
  return {
    items,
    store,
    restore() {
      if (had) Object.defineProperty(globalThis, "localStorage", had);
      else delete (globalThis as { localStorage?: Storage }).localStorage;
    },
  };
}
const KEY = "cmux.acpmux.responseAnnotationDrafts.v1";
type Stored = Record<string, Record<string, unknown>[]>;

test("past the storage budget the largest files go first, across chats; the rest are kept", () => {
  const fake = fakeStorage();
  resetAnnotationStore();
  try {
    const small = addAnnotation("chat-a", "small", source);
    addAnnotationAttachments("chat-a", small, [png("s1", "A".repeat(1_000))]);
    const big = addAnnotation("chat-b", "big", source);
    addAnnotationAttachments("chat-b", big, [png("b1", "B".repeat(4_500_000))]);
    flushAnnotationDrafts();
    const saved = JSON.parse(fake.items.get(KEY) ?? "{}") as Stored;
    const a = saved["chat-a"]?.[0];
    const b = saved["chat-b"]?.[0];
    expect(b?.bytesDropped).toBe(true);
    expect(b?.attachments).toBeUndefined();
    expect(a?.bytesDropped).toBeUndefined();
    expect((a?.attachments as unknown[] | undefined)?.length).toBe(1);
    // This pane still holds the big file.
    expect(annotationDraft("chat-b").annotations[0]?.attachments?.length).toBe(1);
  } finally {
    resetAnnotationStore();
    fake.restore();
  }
});

test("a pane that does not hold a chat's files keeps its mark when it saves the chat", () => {
  const fake = fakeStorage();
  resetAnnotationStore();
  try {
    // Another pane's full storage left this chat words-only, marked.
    fake.items.set(
      KEY,
      JSON.stringify({ chat: [{ id: "x1", text: "words", source, annotation: "c", bytesDropped: true }] }),
    );
    expect(annotationDraft("chat").annotations[0]?.attachments).toBeUndefined();
    setAnnotationComment("chat", "x1", "edited here");
    flushAnnotationDrafts();
    const saved = JSON.parse(fake.items.get(KEY) ?? "{}") as Stored;
    expect(saved.chat?.[0]?.bytesDropped).toBe(true);
    expect(saved.chat?.[0]?.annotation).toBe("edited here");
    // The pane that holds the bytes hears the write and keeps them.
    resetAnnotationStore();
    fake.items.set(KEY, JSON.stringify({ chat: [{ id: "x1", text: "words", source }] }));
    const id = addAnnotation("chat2", "t", source);
    addAnnotationAttachments("chat2", id, [png("k1", "K".repeat(50))]);
    const before = annotationDraft("chat2").annotations[0]?.attachments?.length;
    expect(before).toBe(1);
  } finally {
    resetAnnotationStore();
    fake.restore();
  }
});

test("a words-only write that storage also refuses leaves the draft in memory, nothing thrown", () => {
  const fake = fakeStorage(10);
  resetAnnotationStore();
  try {
    const id = addAnnotation("chat", "words past any quota", source);
    addAnnotationAttachments("chat", id, [png("q1", "Q".repeat(100))]);
    expect(() => flushAnnotationDrafts()).not.toThrow();
    expect(annotationDraft("chat").annotations[0]?.attachments?.length).toBe(1);
  } finally {
    resetAnnotationStore();
    fake.restore();
  }
});

test("a read of annotation files in flight holds the composer's send until it lands", async () => {
  resetAnnotationStore();
  const done = beginAnnotationRead("chat");
  expect(annotationFilesReading("chat")).toBe(1);
  let settled = false;
  const waiting = annotationReadsSettled("chat").then(() => {
    settled = true;
  });
  await Promise.resolve();
  expect(settled).toBe(false);
  done();
  done();
  await waiting;
  expect(settled).toBe(true);
  expect(annotationFilesReading("chat")).toBe(0);
  resetAnnotationStore();
});

test("a read that never settles stops holding the send after the wait, with a false answer, and holds no later send", async () => {
  resetAnnotationStore();
  const stuck = beginAnnotationRead("chat");
  expect(await annotationReadsSettled("chat", 5)).toBe(false);
  expect(annotationFilesReading("chat")).toBe(0);
  expect(await annotationReadsSettled("chat", 5)).toBe(true);
  // The late end of the let-go read touches nothing of a newer one.
  const next = beginAnnotationRead("chat");
  stuck();
  expect(annotationFilesReading("chat")).toBe(1);
  next();
  expect(annotationFilesReading("chat")).toBe(0);
  resetAnnotationStore();
});

test("a viewer's put keeps a browser pick's crop and a comment's files the viewer never held", () => {
  resetAnnotationStore();
  const image = { mimeType: "image/png" as const, data: "AAAA" };
  applyViewerAnnotation("chat-v", { op: "put", annotation: { ...fileAnnotation, image } });
  applyViewerAnnotation("chat-v", { op: "put", annotation: { ...fileAnnotation, annotation: "edited in the viewer" } });
  const [only] = annotationDraft("chat-v").annotations;
  expect(only?.annotation).toBe("edited in the viewer");
  expect(only?.image).toEqual(image);
  resetAnnotationStore();
});

test("files read for an annotation whose editor closed still land; a message past 31 MiB is refused whole", () => {
  resetAnnotationStore();
  const id = addAnnotation("chat", "words", source);
  // The editor closed (its state gone) while the read ran: the store still takes the files.
  expect(addAnnotationAttachments("chat", id, [png("e1", "E".repeat(10))]).added).toBe(1);
  expect(
    filesTooLargeForMessage([{ data: "x".repeat(20 * 1024 * 1024) }, { data: "y".repeat(11 * 1024 * 1024) }]),
  ).toBe(true);
  expect(filesTooLargeForMessage([{ data: "x".repeat(20 * 1024 * 1024) }, { data: "y".repeat(2 * 1024 * 1024) }])).toBe(
    false,
  );
  resetAnnotationStore();
});

test("citing a later annotation prunes earlier uncited ones so numbering resets to 1 instead of pinning", () => {
  resetAnnotationStore();
  const chat = "uncited-reset-chat";
  const a1: ResponseAnnotation = { id: "u1", text: "one", source };
  const a2: ResponseAnnotation = { id: "u2", text: "two", source };
  const a3: ResponseAnnotation = { id: "u3", text: "three", source };
  const a4: ResponseAnnotation = { id: "u4", text: "four", source };
  const a5: ResponseAnnotation = { id: "u5", text: "five", source };
  const next: ResponseAnnotation = { id: "u-next", text: "next", source };
  trackSentAnnotations(chat, [a1, a2, a3]);
  // Agent cites #3 while #1 and #2 went uncited: all <= 3 clear so the next draft starts at 1.
  markAnnotationAnswered(3, a3.id);
  expect(numberedAnnotations([next], chat).map((item) => item.number)).toEqual([1]);

  // If #4 and #5 are still pending when #3 is cited, #4 and #5 remain pending until #5 is cited.
  resetAnnotationStore();
  trackSentAnnotations(chat, [a1, a2, a3, a4, a5]);
  markAnnotationAnswered(3, a3.id);
  expect(numberedAnnotations([next], chat).map((item) => item.number)).toEqual([6]);
  markAnnotationAnswered(5, a5.id);
  expect(numberedAnnotations([next], chat).map((item) => item.number)).toEqual([1]);
  resetAnnotationStore();
});
