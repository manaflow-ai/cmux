// l10n-allow-file: test fixtures.
// Response annotations (annotationModel.ts): the draft per chat, the block the send puts before the
// person's words, and the bubble's read of it.
import { afterAll, expect, test } from "bun:test";
import {
  DIRECTIVE_RE,
  addAnnotation,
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
  setAnnotationComment,
  withAnnotations,
  withoutAnnotationsBlock,
  withoutAnnotationsRow,
  withRequest,
  type ResponseAnnotation,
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
    expect(parsed?.annotations).toEqual(sent);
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
  expect(parseAnnotatedPrompt(edited)?.annotations).toEqual(sent);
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
  expect(parsed?.annotations).toEqual([fileAnnotation]);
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
  expect(parseAnnotatedPrompt(withAnnotations("fix it", [diffAnnotation]))?.annotations).toEqual([diffAnnotation]);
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
  expect(parseAnnotatedPrompt(withAnnotations("fix it", [browserPick]))?.annotations).toEqual([browserPick]);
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
