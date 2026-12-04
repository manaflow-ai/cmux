// l10n-allow-file: test fixtures.
// Response annotations (annotationModel.ts): the draft per chat, the block the send puts before the
// person's words, and the bubble's read of it.
import { expect, test } from "bun:test";
import {
  DIRECTIVE_RE,
  addAnnotation,
  annotationDraft,
  annotationsBlock,
  clearAnnotations,
  openAnnotationEditor,
  parseAnnotatedPrompt,
  removeAnnotation,
  sentAnnotation,
  rememberSentAnnotations,
  setAnnotationComment,
  withAnnotations,
  withoutAnnotationsBlock,
  withoutAnnotationsRow,
  type ResponseAnnotation,
} from "./annotationModel";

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
  expect(sentAnnotation(1)?.id).toBe("a1");
  expect(sentAnnotation(3)).toBeUndefined();
  const found = [...'see :cmux-annotation{index="2" id="a2"} and :cmux-annotation{index="1"}'.matchAll(DIRECTIVE_RE)];
  expect(found.map((match) => [match[1], match[2]])).toEqual([
    ["2", "a2"],
    ["1", undefined],
  ]);
  expect([...':cmux-annotation{index="0"}'.matchAll(DIRECTIVE_RE)]).toEqual([]);
});
