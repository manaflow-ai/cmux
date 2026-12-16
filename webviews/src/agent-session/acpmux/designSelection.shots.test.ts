import { expect, test } from "bun:test";
import { annotationShots } from "./designSelection";
import { resetAnnotationStore, trackSentAnnotations } from "./annotations/annotationModel";

test("a later send uses the running prompt number for its crop and files", () => {
  const source = { messageId: "row", startOffset: 0, endOffset: 4 };
  trackSentAnnotations("chat", [{ id: "first", text: "text", source }]);
  const shots = annotationShots(
    [
      {
        id: "next",
        text: "next",
        source,
        image: { mimeType: "image/png", data: "iVBORw0KGgo=" },
        attachments: [{ id: "file", kind: "text", name: "log.txt", mimeType: "text/plain", size: 2, text: "hi" }],
      },
    ],
    "chat",
  );
  resetAnnotationStore();
  expect(shots.map((shot) => shot.name)).toEqual(["Annotation 2.png", "Annotation 2 - log.txt"]);
});

test("each pick's crop goes as an image named for its number among the sent annotations", () => {
  const source = { messageId: "browser:tab-a", startOffset: 0, endOffset: 0 };
  const shots = annotationShots([
    { id: "reply-1", text: "words", source },
    { id: "design-1", text: "Sign in", source, image: { mimeType: "image/png", data: "iVBORw0KGgo=" } },
  ]);
  expect(shots).toEqual([
    {
      id: "design-1-shot",
      kind: "image",
      name: "Annotation 2.png",
      mimeType: "image/png",
      size: 9,
      data: "iVBORw0KGgo=",
    },
  ]);
});

test("a comment's files go after its crop, each named for its annotation's number", () => {
  const source = { messageId: "row-1", startOffset: 0, endOffset: 0 };
  const shots = annotationShots([
    {
      id: "reply-1",
      text: "words",
      source,
      attachments: [
        { id: "f1", kind: "image", name: "plan.png", mimeType: "image/png", size: 8, data: "iVBORw0KGgo=" },
        { id: "f2", kind: "text", name: "log.txt", mimeType: "text/plain", size: 2, text: "hi" },
      ],
    },
  ]);
  expect(shots.map((shot) => [shot.id, shot.kind, shot.name])).toEqual([
    ["reply-1-file-f1", "image", "Annotation 1 - plan.png"],
    ["reply-1-file-f2", "text", "Annotation 1 - log.txt"],
  ]);
  expect(shots[1]?.text).toBe("hi");
});
