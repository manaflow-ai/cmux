import { describe, expect, test } from "bun:test";
import {
  annotationNumberRuns,
  numberedAnnotations,
  parseRecord,
  resetAnnotationStore,
  sameAnnotations,
  trackSentAnnotations,
  untrackSentAnnotations,
  withoutAnnotationsRow,
  type ResponseAnnotation,
} from "../src/agent-session/acpmux/annotations/annotationModel";

function makeAnnotation(overrides: Partial<ResponseAnnotation> = {}): ResponseAnnotation {
  return {
    id: "a1",
    text: "selected text",
    annotation: "please fix this",
    source: { messageId: "m1", startOffset: 0, endOffset: 13 },
    ...overrides,
  };
}

describe("Wave 81 — annotationModel zero-JSON structural equality & single-pass helpers", () => {
  test("sameAnnotations compares structurally with zero JSON.stringify calls", () => {
    const origStringify = JSON.stringify;
    let stringifyCalls = 0;
    JSON.stringify = ((...args: Parameters<typeof JSON.stringify>) => {
      stringifyCalls += 1;
      return origStringify(...args);
    }) as typeof JSON.stringify;
    try {
      const a = [
        makeAnnotation({
          where: { kind: "diff", root: "/repo", path: "a.ts", side: "additions", startLine: 1, endLine: 5 },
          image: { data: "abcd", mimeType: "image/png" },
          attachments: [{ id: "f1", kind: "text", name: "a.txt", mimeType: "text/plain", size: 4, text: "1234" }],
        }),
      ];
      const b = [
        makeAnnotation({
          where: { kind: "diff", root: "/repo", path: "a.ts", side: "additions", startLine: 1, endLine: 5 },
          image: { data: "wxyz", mimeType: "image/png" },
          attachments: [{ id: "f1", kind: "text", name: "a.txt", mimeType: "text/plain", size: 4, text: "9876" }],
        }),
      ];
      expect(sameAnnotations(a, b)).toBe(true);
      expect(
        sameAnnotations(a, [
          makeAnnotation({
            where: { kind: "diff", root: "/repo", path: "a.ts", side: "deletions", startLine: 1, endLine: 5 },
            image: { data: "wxyz", mimeType: "image/png" },
            attachments: [{ id: "f1", kind: "text", name: "a.txt", mimeType: "text/plain", size: 4, text: "9876" }],
          }),
        ]),
      ).toBe(false);
      expect(
        sameAnnotations(a, [
          makeAnnotation({
            where: { kind: "diff", root: "/repo", path: "a.ts", side: "additions", startLine: 1, endLine: 5 },
            image: { data: "abcde", mimeType: "image/png" },
            attachments: [{ id: "f1", kind: "text", name: "a.txt", mimeType: "text/plain", size: 4, text: "9876" }],
          }),
        ]),
      ).toBe(false);
      expect(
        sameAnnotations(a, [
          makeAnnotation({
            where: { kind: "diff", root: "/repo", path: "a.ts", side: "additions", startLine: 1, endLine: 5 },
            image: { data: "wxyz", mimeType: "image/png" },
            attachments: [{ id: "f1", kind: "text", name: "a.txt", mimeType: "text/plain", size: 5, text: "98765" }],
          }),
        ]),
      ).toBe(false);
      expect(stringifyCalls).toBe(0);
    } finally {
      JSON.stringify = origStringify;
    }
  });

  test("annotationNumberRuns handles sorted fast path, duplicates, and unsorted input", () => {
    expect(annotationNumberRuns([])).toBe("");
    expect(annotationNumberRuns([3])).toBe("3");
    expect(annotationNumberRuns([1, 2, 3, 5])).toBe("1\u20133, 5");
    expect(annotationNumberRuns([5, 2, 3, 2, 4])).toBe("2\u20135");
  });

  test("withoutAnnotationsRow returns the exact same row reference when no annotation block is present", () => {
    const row = {
      text: "just a normal prompt",
      inlineParts: [
        { kind: "text", text: "just a normal prompt" },
        { kind: "image", text: undefined },
      ],
    };
    expect(withoutAnnotationsRow(row)).toBe(row);
  });

  test("trackSentAnnotations, numberedAnnotations, untrackSentAnnotations, and parseRecord preserve semantics", () => {
    resetAnnotationStore();
    const a1 = makeAnnotation({ id: "s1" });
    const a2 = makeAnnotation({ id: "s2" });
    const a3 = makeAnnotation({ id: "s3" });
    trackSentAnnotations("chat-1", [a1, a2]);
    const next = numberedAnnotations([a2, a3], "chat-1");
    expect(next.map((item) => [item.id, item.number])).toEqual([
      ["s2", 2],
      ["s3", 3],
    ]);
    untrackSentAnnotations("chat-1", [a1, a2]);
    expect(numberedAnnotations([a3], "chat-1").map((item) => item.number)).toEqual([1]);

    const parsed = parseRecord(JSON.stringify({ "chat-1": [a1] }));
    expect(parsed.get("chat-1")?.map((item) => item.id)).toEqual(["s1"]);
    resetAnnotationStore();
  });
});
