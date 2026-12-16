// A video attached in the annotation box is an attachment, not an error (Leo, 2026-12-16, in the
// response-annotation box: "i also tried to attach a video inside this and it was weird!").
import { afterAll, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { readAttachments, type KnownPaths } from "../attachments";
import { addAnnotationAttachments, addAnnotation, annotationDraft, resetAnnotationStore } from "./annotationModel";

afterAll(resetAnnotationStore);
import { videoLinks } from "./annotationVideos";

const movie = () =>
  new File([new Uint8Array([0, 0, 0, 20])], "Screen Recording 2026-12-15 at 9.17.56 PM.mov", {
    type: "video/quicktime",
  });
const POSTER = "data:image/jpeg;base64,/9j/4AAQ";
const info = { durationMs: 4000, width: 640, height: 360, poster: POSTER, frames: [] };
const paths = (path: string) => async (): Promise<KnownPaths> => [{ path, folder: false }];

test("before: the file reader refuses a movie, as the box said", async () => {
  const { attachments, errors } = await readAttachments([movie()], true);
  expect(attachments).toHaveLength(0);
  expect(errors[0]?.reason).toBe("unsupported");
});

test("a movie on a known path becomes a link chip with its poster, and the rest is left for the reader", async () => {
  const text = new File(["hello"], "notes.txt", { type: "text/plain" });
  const { links, rest } = await videoLinks(
    [movie(), text],
    paths("/Users/me/Desktop/Screen Recording.mov"),
    async () => info,
  );
  expect(links).toHaveLength(1);
  expect(links[0]).toMatchObject({ kind: "link", path: "/Users/me/Desktop/Screen Recording.mov" });
  expect(links[0]!.video?.poster).toBe(POSTER);
  expect(rest).toEqual([text]);
});

test("a movie with no path of this Mac stays with the reader (its refusal wraps in the box)", async () => {
  const { links, rest } = await videoLinks(
    [movie()],
    async () => undefined,
    async () => info,
  );
  expect(links).toHaveLength(0);
  expect(rest).toHaveLength(1);
});

test("the annotation keeps the link: an attachment with its path and poster, no error", async () => {
  const session = "video-annotation-test";
  const id = addAnnotation(session, "words", { messageId: "m", startOffset: 0, endOffset: 5 });
  const { links } = await videoLinks([movie()], paths("/Users/me/Desktop/a.mov"), async () => info);
  const result = addAnnotationAttachments(session, id, links);
  expect(result.added).toBe(1);
  expect(result.refused).toEqual([]);
  const kept = annotationDraft(session).annotations[0]!.attachments![0]!;
  expect(kept).toMatchObject({ kind: "link", path: "/Users/me/Desktop/a.mov", poster: POSTER });
});

test("what a refusal says wraps inside the editor instead of running off its edge", () => {
  const css = readFileSync(join(import.meta.dir, "../../../annotations/annotations.css"), "utf8");
  const start = css.indexOf(".cv-annotation-editor__file-note {");
  expect(start).toBeGreaterThanOrEqual(0);
  const block = css.slice(start, css.indexOf("\n}", start));
  expect(block).toContain("white-space: normal");
  expect(block).not.toContain("nowrap");
});
