// File classification shared by tool-result discovery and the reply media player. No rendering
// or loading happens here; every discovered file still goes through the host's media policy.
import { linkPath } from "./paths";

// schemas/web-media/policy.json writes these down once for both chat panes (web-media-policy.test.ts).
export const VIDEO_EXTENSIONS: readonly string[] = ["mp4", "m4v", "mov", "webm"];
export const AUDIO_EXTENSIONS: readonly string[] = ["mp3", "m4a", "aac", "wav", "flac"];
export const MEDIA_EXTENSIONS: readonly string[] = [...VIDEO_EXTENSIONS, ...AUDIO_EXTENSIONS];

const MEDIA_KIND_BY_EXT = new Map<string, "video" | "audio">();
for (let i = 0; i < VIDEO_EXTENSIONS.length; i += 1) MEDIA_KIND_BY_EXT.set(VIDEO_EXTENSIONS[i]!, "video");
for (let i = 0; i < AUDIO_EXTENSIONS.length; i += 1) MEDIA_KIND_BY_EXT.set(AUDIO_EXTENSIONS[i]!, "audio");

/// Whether `src` (a path or `file://` URL) names a video or an audio file, by its extension.
export function mediaKind(src: string): "video" | "audio" | undefined {
  const raw = linkPath(src) ?? src;
  const q = raw.indexOf("?");
  const h = raw.indexOf("#");
  const cut = q < 0 ? h : h < 0 ? q : q < h ? q : h;
  const path = cut < 0 ? raw : raw.slice(0, cut);
  const dot = path.lastIndexOf(".");
  if (dot < 0 || dot === path.length - 1) return undefined;
  return MEDIA_KIND_BY_EXT.get(path.slice(dot + 1).toLowerCase());
}
