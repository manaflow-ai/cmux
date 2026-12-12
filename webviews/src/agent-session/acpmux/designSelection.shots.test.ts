import { expect, test } from "bun:test";
import { annotationShots } from "./designSelection";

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
