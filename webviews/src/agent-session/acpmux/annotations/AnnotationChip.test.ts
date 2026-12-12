import { expect, test } from "bun:test";
import type { Translate } from "../i18n";
import { annotationChipLabel } from "./AnnotationChip";

const source = { messageId: "message", startOffset: 0, endOffset: 1 };
const t: Translate = (key, values) =>
  key === "annotation.label" ? `Annotation ${values?.number}` : `Annotations ${values?.range}`;

test("a single annotation chip shows its running number", () => {
  expect(
    annotationChipLabel(t, [{ id: "annotation-2", text: "selected", source, number: 2 }]),
  ).toBe("Annotation 2");
});

test("a multi-annotation chip shows its running range", () => {
  expect(
    annotationChipLabel(t, [
      { id: "annotation-4", text: "first", source, number: 4 },
      { id: "annotation-5", text: "second", source, number: 5 },
    ]),
  ).toBe("Annotations 4–5");
});
