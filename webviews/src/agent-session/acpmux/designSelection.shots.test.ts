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
