// Regression tests for attaching pictures and videos in the response-annotations input box
// (Leo: "i also tried attaching a pic/vid into the annotations input box and it didn't work!").
import { afterEach, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { attachmentBlocks, isImageFile, type DroppedKind, type KnownPaths } from "../attachments";
import { annotationShots } from "../designSelection";
import {
  addAnnotation,
  addAnnotationAttachments,
  annotationDraft,
  annotationsBlock,
  resetAnnotationStore,
} from "./annotationModel";
import { prepareAnnotationAttachments } from "./annotationAttachments";

afterEach(resetAnnotationStore);

const MOVIE_NAME = "Screen Recording 2026-12-17 at 6.31.21 PM.mov";
const POSTER = "data:image/jpeg;base64,/9j/4AAQ";
const VIDEO_INFO = {
  durationMs: 4200,
  width: 1280,
  height: 720,
  poster: POSTER,
  frames: [{ atMs: 1000, data: "Rk9P" }],
};

const movieFile = (name = MOVIE_NAME, type = "video/quicktime") =>
  new File([new Uint8Array([0, 0, 0, 20])], name, { type });

const pngFile = (name = "Screenshot.png", type = "image/png") =>
  new File([new Uint8Array([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])], name, { type });

test("attaching a video via choose, paste, or drop passes the gesture kind and keeps poster + frames", async () => {
  for (const kind of ["choose", "paste", "drop"] as const) {
    const seen: Array<{ kind: DroppedKind; names: string[] }> = [];
    const { attachments, errors } = await prepareAnnotationAttachments([movieFile()], {
      kind,
      takesImages: true,
      localPaths: async (k, files): Promise<KnownPaths> => {
        seen.push({ kind: k, names: files.map((f) => f.name) });
        return [{ path: `/tmp/media/${MOVIE_NAME}`, folder: false }];
      },
      ask: async (method, params) => {
        expect(method).toBe("video.info");
        expect(params.src).toBe(`/tmp/media/${MOVIE_NAME}`);
        return VIDEO_INFO;
      },
    });
    expect(errors).toEqual([]);
    expect(seen).toEqual([{ kind, names: [MOVIE_NAME] }]);
    expect(attachments).toHaveLength(1);
    expect(attachments[0]).toMatchObject({
      kind: "link",
      path: `/tmp/media/${MOVIE_NAME}`,
      mimeType: "video/quicktime",
      video: VIDEO_INFO,
    });
  }
});

test("mixed pic + video batch queries localPaths once with both files and attaches both", async () => {
  const calls: string[][] = [];
  const pic = pngFile("Screenshot.png", "");
  const vid = movieFile("clip.mp4", "video/mp4");
  expect(isImageFile(pic)).toBe(true);

  const { attachments, errors } = await prepareAnnotationAttachments([pic, vid], {
    kind: "choose",
    takesImages: true,
    localPaths: async (_kind, files): Promise<KnownPaths> => {
      calls.push(files.map((f) => f.name));
      return [
        { path: "/tmp/media/Screenshot.png", folder: false },
        { path: "/tmp/media/clip.mp4", folder: false },
      ];
    },
    ask: async () => VIDEO_INFO,
  });

  expect(calls).toEqual([["Screenshot.png", "clip.mp4"]]);
  expect(errors).toEqual([]);
  expect(attachments).toHaveLength(2);
  expect(attachments[0]).toMatchObject({ path: "/tmp/media/Screenshot.png", mimeType: "image/png" });
  expect(attachments[1]).toMatchObject({ kind: "link", path: "/tmp/media/clip.mp4", mimeType: "video/mp4" });

  // Both persist in the annotation store and serialize for sending to the agent.
  const session = "mixed-media-annotation";
  const id = addAnnotation(session, "selected reply text", { messageId: "m1", startOffset: 0, endOffset: 19 });
  const added = addAnnotationAttachments(session, id, attachments);
  expect(added.added).toBe(2);
  expect(added.refused).toEqual([]);

  const saved = annotationDraft(session).annotations[0]!;
  expect(saved.attachments).toHaveLength(2);
  expect(saved.attachments![1]!.poster).toBe(POSTER);

  const block = annotationsBlock([saved], session);
  expect(block).toContain("Annotation 1 - Screenshot.png");
  expect(block).toContain("Annotation 1 - clip.mp4");

  const shots = annotationShots([saved], session);
  expect(shots).toHaveLength(2);
  const videoBlocks = attachmentBlocks(shots[1]!);
  expect(videoBlocks[0]).toMatchObject({ type: "resource_link", name: "Annotation 1 - clip.mp4" });
  expect(videoBlocks.some((b) => b.type === "image" && b.data === "Rk9P")).toBe(true);
});

test("remote/cloud chat without localPaths uploads videos and fallback images via upload", async () => {
  const uploaded: string[] = [];
  const { attachments, errors, notes } = await prepareAnnotationAttachments(
    [movieFile(), pngFile("photo.png", "image/png")],
    {
      kind: "drop",
      takesImages: true,
      upload: async (files) => {
        uploaded.push(...files.map((f) => f.name));
        return { paths: files.map((f) => `/remote/uploads/${f.name}`) };
      },
    },
  );

  expect(errors).toEqual([]);
  expect(notes).toEqual([]);
  expect(uploaded).toContain(MOVIE_NAME);
  expect(attachments).toHaveLength(2);
  expect(attachments[0]).toMatchObject({
    kind: "link",
    path: `/remote/uploads/${MOVIE_NAME}`,
    saved: true,
    mimeType: "video/quicktime",
  });

  const session = "cloud-media-annotation";
  const id = addAnnotation(session, "words", { messageId: "m2", startOffset: 0, endOffset: 5 });
  const added = addAnnotationAttachments(session, id, attachments);
  expect(added.added).toBe(2);
  expect(added.refused).toEqual([]);
});

test("pasting duplicate screenshots deduplicates twin copies instead of refusing", async () => {
  const bytes = new Uint8Array([0x89, 0x50, 0x4e, 0x47, 1, 2, 3, 4]);
  const a = new File([bytes], "shot.png", { type: "image/png" });
  const b = new File([bytes], "shot.png", { type: "image/png" });
  const { attachments, errors } = await prepareAnnotationAttachments([a, b], {
    kind: "paste",
    takesImages: true,
    upload: async (files) => ({ paths: files.map((f) => `/remote/${f.name}`) }),
  });
  expect(errors).toEqual([]);
  expect(attachments).toHaveLength(1);
});

test("video with no localPaths and no upload returns unsupported error; takesImages=false rejects images", async () => {
  const { attachments, errors } = await prepareAnnotationAttachments([movieFile(), pngFile()], {
    kind: "choose",
    takesImages: false,
  });
  expect(attachments).toHaveLength(0);
  expect(errors).toEqual([
    { name: MOVIE_NAME, reason: "unsupported" },
    { name: "Screenshot.png", reason: "imagesUnsupported" },
  ]);
});

test("error note CSS wraps cleanly instead of clipping horizontally", () => {
  const css = readFileSync(join(import.meta.dir, "../../../annotations/annotations.css"), "utf8");
  const start = css.indexOf(".cv-annotation-editor__file-note {");
  expect(start).toBeGreaterThanOrEqual(0);
  const block = css.slice(start, css.indexOf("\n}", start));
  expect(block).toContain("white-space: normal");
  expect(block).toContain("overflow-wrap: anywhere");
  expect(block).not.toContain("nowrap");
});
