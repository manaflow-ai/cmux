// The host's reads of videos sent without frames (`video.info`), for their tiles (SentVideoTile.tsx) and for the app's
// Metal transcript (metalRows/clips.ts).
import { callChipHost } from "../chips/host";
import { parseVideoInfo, type VideoInfo } from "../composer/videoAttachments";
import { lengthOf } from "../composer/videoPrompt";
import type { Translate } from "../i18n";
import { noteVideoSize, type SentVideo } from "./sentVideos";

/// By path: each file read once per page, the most recent READS_KEPT kept (a poster is a JPEG of at most 320 px).
/// `info`: what an ended read said.
const reads = new Map<string, { answer: Promise<VideoInfo | undefined>; info?: VideoInfo }>();
const READS_KEPT = 64;

export function readVideo(path: string): Promise<VideoInfo | undefined> {
  let read = reads.get(path);
  if (!read) {
    // A refusal is not kept: a host not ready yet (a reload, a reconnect) is asked again by the next tile.
    const answer = callChipHost("video.info", { src: path }).then(
      (said) => {
        const info = parseVideoInfo(said);
        // A tile drawn again, and its row's estimate, take this box from the first frame.
        if (info) noteVideoSize(path, info);
        made.info = info;
        return info;
      },
      () => {
        reads.delete(path);
        return undefined;
      },
    );
    const made: { answer: typeof answer; info?: VideoInfo } = { answer };
    read = made;
    reads.set(path, read);
    if (reads.size > READS_KEPT) reads.delete(reads.keys().next().value!);
  }
  return read.answer;
}

/// What the read of the video at `path` said, once it ended.
export const knownVideo = (path: string): VideoInfo | undefined => reads.get(path)?.info;

/// `video` with the poster and length its file has, for one whose row has no poster.
export const withVideoInfo = (video: SentVideo, info: VideoInfo): SentVideo => ({
  ...video,
  length: video.length ?? lengthOf(info.durationMs),
  // Its own shape once read, when the row knew neither its size nor its chip's shape.
  ...((video.width && video.height) || video.shape ? {} : { width: info.width, height: info.height }),
  poster: { id: `${video.path}:poster`, mimeType: "image/jpeg", src: info.poster },
});

/// What a video's tile is called.
export const videoLabel = (t: Translate, { name, length }: SentVideo): string =>
  length ? t("composer.playVideo", { name, length }) : t("media.play");

/// The waits before a poster whose read failed is read again, in ms; the last repeats while the tile
/// shows.
export const posterRetry = { delaysMs: [2_000, 5_000, 15_000, 60_000] as readonly number[] };
