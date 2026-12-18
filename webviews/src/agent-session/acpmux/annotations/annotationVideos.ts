// A video picked for an annotation's comment goes on it as it goes on the composer: kept where it is
// on this Mac, by its path, with its poster for the thumbnail (composer/intakeFiles.ts links it,
// composer/videoAttachments.ts asks the host for the poster). Reading its bytes as a text file is what
// made "x.mov is not supported" (Leo, 2026-12-16, in the response-annotation box: "i also tried to
// attach a video inside this and it was weird!").
import { alignPaths, LOCAL_PATHS_DEADLINE_MS, settleWithin } from "../composer/intakeFiles";
import { isVideoName, parseVideoInfo, VIDEO_INFO_DEADLINE_MS } from "../composer/videoAttachments";
import { callChipHost } from "../chips/host";
import { linkAttachment, type ComposerAttachment, type KnownPaths } from "../attachments";

/** `files` split in two: the videos the host knows the path of, as link chips with their poster, and the
 *  rest (other files, and videos on no path of this Mac) for the composer's file reader. */
export async function videoLinks(
  files: File[],
  localPaths?: (files: File[]) => Promise<KnownPaths | undefined>,
  ask: (method: string, params: Record<string, unknown>) => Promise<unknown> = callChipHost,
): Promise<{ links: ComposerAttachment[]; rest: File[] }> {
  const videos = files.filter((file) => isVideoName(file.name));
  if (!videos.length || !localPaths) return { links: [], rest: files };
  const items = await settleWithin(localPaths(videos), LOCAL_PATHS_DEADLINE_MS);
  const known = items && items.length !== videos.length ? alignPaths(videos, items) : items;
  const taken = new Set<File>();
  const links = await Promise.all(
    videos.flatMap((file, index) => {
      const item = known?.[index];
      if (!item || item.folder || !isVideoName(item.path)) return [];
      taken.add(file);
      return [linkOf(file, item.path, ask)];
    }),
  );
  return { links, rest: files.filter((file) => !taken.has(file)) };
}

async function linkOf(
  file: File,
  path: string,
  ask: (method: string, params: Record<string, unknown>) => Promise<unknown>,
): Promise<ComposerAttachment> {
  const link = { ...linkAttachment(path, false), mimeType: file.type || "video/quicktime", size: file.size };
  // The poster is a nicety: a host that does not answer in time leaves the film glyph.
  const answer = await settleWithin(ask("video.info", { src: path }), VIDEO_INFO_DEADLINE_MS);
  const video = parseVideoInfo(answer);
  return video ? { ...link, video } : link;
}
