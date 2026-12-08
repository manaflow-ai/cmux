// Every chat surface plays a video through one player: chips/ReplyMedia.tsx (ReplyMedia, RemoteMedia,
// VideoThumbnail, VideoViewer) and its playback row (chips/VideoPlayback.tsx). An agent's reply, a
// sub-session or offered session, a past or imported chat, a subagent's transcript and a report all draw
// Markdown (conversation/Markdown.tsx), which reaches video only through those. Lawrence, 2026-12-05: "we
// need this to be better for chat trajectories as well; not just chief", with one shared video component,
// not a copy per surface. This fails when a page file draws its own <video>, so a new surface uses the
// shared player or says here why it cannot.
import { expect, test } from "bun:test";
import { readdirSync, readFileSync } from "node:fs";
import path from "node:path";

const SRC = path.join(import.meta.dir, "..", "src");

/** The files that may draw a <video>, each with why. */
const ALLOWED: Record<string, string> = {
  "agent-session/acpmux/chips/ReplyMedia.tsx": "the shared player every chat surface uses",
  "agent-session/acpmux/chips/VideoPlayback.tsx": "the shared player's large view",
  "pages/home-channels/AttachmentViews.tsx":
    "a file a person uploads to a channel, played from the attachment service's signed link (renewed when it expires); its poster is the shared VideoThumbnail",
  "pages/changelog/ReleaseParts.tsx": "release notes media, not a chat",
};

function sources(dir: string): string[] {
  return readdirSync(dir, { withFileTypes: true }).flatMap((entry) => {
    const file = path.join(dir, entry.name);
    if (entry.isDirectory()) return sources(file);
    return /\.tsx$/.test(entry.name) && !/\.(test|gallery)\.tsx$/.test(entry.name) ? [file] : [];
  });
}

/** Whether `text` draws a <video> element (a comment that names one does not). */
function drawsVideo(text: string): boolean {
  return text
    .split("\n")
    .some((line) => !/^\s*(\/\/|\*|\/\*)/.test(line) && /<video(?:[\s>/]|$)/.test(line) && !/`[^`]*<video/.test(line));
}

test("only the shared player draws a video in a chat", () => {
  const drawing = sources(SRC)
    .filter((file) => drawsVideo(readFileSync(file, "utf8")))
    .map((file) => path.relative(SRC, file).split(path.sep).join("/"))
    .sort();
  expect(drawing).toEqual(Object.keys(ALLOWED).sort());
});

test("the check sees a <video> and skips a comment that names one", () => {
  expect(drawsVideo('return <video src={src} />;')).toBe(true);
  expect(drawsVideo("      <video\n        src={src}")).toBe(true);
  expect(drawsVideo("// each a `<video> frame at <time>` image")).toBe(false);
});
