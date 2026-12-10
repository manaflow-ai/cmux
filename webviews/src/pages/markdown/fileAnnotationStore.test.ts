import { describe, expect, test } from "bun:test";
import {
  changeFileAnnotation,
  fileAnnotationsNow,
  receiveFileAnnotations,
  refuseFileAnnotation,
  settleFileAnnotation,
  type FileAnnotation,
} from "./fileAnnotationStore";

const item = (path: string, id: string, annotation?: string): FileAnnotation => ({
  id,
  text: "words",
  ...(annotation ? { annotation } : {}),
  source: { messageId: `file:${path}`, startOffset: 4, endOffset: 9 },
  where: { kind: "file", path },
});

/** The chat's echo as the host sends it: its JSON sorts each object's keys. */
const echo = (...items: FileAnnotation[]) =>
  JSON.parse(
    JSON.stringify({ annotations: items }, (_, value) =>
      value && typeof value === "object" && !Array.isArray(value)
        ? Object.fromEntries(Object.entries(value).sort(([a], [b]) => a.localeCompare(b)))
        : value,
    ),
  );

const ids = () => fileAnnotationsNow().map((one) => one.id);

describe("the markdown page's copy of the chat's draft", () => {
  test("an echo with its keys sorted settles a put, so the chat's later removal shows", () => {
    receiveFileAnnotations({ annotations: [] }, "/a.md");
    changeFileAnnotation("a1", item("/a.md", "a1"));
    receiveFileAnnotations(echo(item("/a.md", "a1")), "/a.md");
    receiveFileAnnotations(echo(), "/a.md");
    expect(ids()).toEqual([]);
  });

  test("a stale echo does not undo a comment made here", () => {
    receiveFileAnnotations(echo(item("/b.md", "b1")), "/b.md");
    changeFileAnnotation("b1", item("/b.md", "b1", "fix this"));
    receiveFileAnnotations(echo(item("/b.md", "b1")), "/b.md");
    expect(fileAnnotationsNow()[0]?.annotation).toBe("fix this");
    receiveFileAnnotations(echo(item("/b.md", "b1", "fix this")), "/b.md");
    expect(fileAnnotationsNow()[0]?.annotation).toBe("fix this");
  });

  test("a send lets the chat's echo decide: kept while refused, gone once sent", () => {
    receiveFileAnnotations(echo(item("/c.md", "c1")), "/c.md");
    changeFileAnnotation("c1", item("/c.md", "c1", "edited"));
    settleFileAnnotation("c1");
    expect(ids()).toEqual(["c1"]);
    receiveFileAnnotations(echo(), "/c.md");
    expect(ids()).toEqual([]);
  });

  test("another file starts a new copy: the last file's pending changes do not follow", () => {
    receiveFileAnnotations({ annotations: [] }, "/d.md");
    changeFileAnnotation("d1", item("/d.md", "d1"));
    receiveFileAnnotations({ annotations: [] }, "/e.md");
    expect(ids()).toEqual([]);
  });

  test("a refused put leaves only what the chat holds, and another file's annotations never show", () => {
    receiveFileAnnotations(echo(item("/f.md", "f1"), item("/g.md", "g1")), "/f.md");
    changeFileAnnotation("f2", item("/f.md", "f2"));
    refuseFileAnnotation("f2");
    expect(ids()).toEqual(["f1"]);
  });
});
