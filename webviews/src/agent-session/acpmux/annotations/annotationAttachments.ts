// Attachment intake for response-annotation comments: matches the main composer's image and video
// support (localPaths + video.info on this Mac, upload fallback on remote/Cloud chats, metadata-free
// image previews with originalPath, and PDF/text reading) so pictures and videos attach reliably via
// picker, paste, or drag-and-drop.
import {
  filesOnce,
  isImageFile,
  linkAttachment,
  readAttachment,
  savedAttachment,
  type AttachmentError,
  type ComposerAttachment,
  type DroppedKind,
  type KnownPaths,
} from "../attachments";
import type { UploadResult } from "../cloudUploads";
import { callChipHost } from "../chips/host";
import { alignPaths, LOCAL_PATHS_DEADLINE_MS, settleWithin } from "../composer/intakeFiles";
import { isVideoName, parseVideoInfo, VIDEO_INFO_DEADLINE_MS } from "../composer/videoAttachments";

const EXTRA_VIDEO_NAME = /\.(webm|mkv|avi|ogv)$/i;
const EXTRA_IMAGE_NAME = /\.(svg)$/i;

export function isVideoFile(file: Pick<File, "name" | "type">): boolean {
  return isVideoName(file.name) || file.type.startsWith("video/") || EXTRA_VIDEO_NAME.test(file.name);
}

export function isImageMedia(file: Pick<File, "name" | "type">): boolean {
  return isImageFile(file) || file.type.startsWith("image/") || EXTRA_IMAGE_NAME.test(file.name);
}

function fallbackMimeType(file: Pick<File, "name" | "type">): string {
  if (file.type) return file.type;
  const lower = file.name.toLowerCase();
  if (lower.endsWith(".mov")) return "video/quicktime";
  if (lower.endsWith(".mp4") || lower.endsWith(".m4v")) return "video/mp4";
  if (lower.endsWith(".webm")) return "video/webm";
  if (lower.endsWith(".mkv")) return "video/x-matroska";
  if (lower.endsWith(".avi")) return "video/x-msvideo";
  if (lower.endsWith(".ogv")) return "video/ogg";
  if (lower.endsWith(".png")) return "image/png";
  if (lower.endsWith(".jpg") || lower.endsWith(".jpeg")) return "image/jpeg";
  if (lower.endsWith(".gif")) return "image/gif";
  if (lower.endsWith(".webp")) return "image/webp";
  if (lower.endsWith(".heic")) return "image/heic";
  if (lower.endsWith(".heif")) return "image/heif";
  if (lower.endsWith(".svg")) return "image/svg+xml";
  if (lower.endsWith(".tiff") || lower.endsWith(".tif")) return "image/tiff";
  if (lower.endsWith(".bmp")) return "image/bmp";
  if (lower.endsWith(".avif")) return "image/avif";
  return "application/octet-stream";
}

export type AnnotationAttachmentOptions = {
  kind: DroppedKind;
  takesImages: boolean;
  localPaths?: (kind: DroppedKind, files: File[], gestureAt?: number) => Promise<KnownPaths | undefined>;
  upload?: (files: File[]) => Promise<UploadResult>;
  ask?: (method: string, params: Record<string, unknown>) => Promise<unknown>;
  gestureAt?: number;
};

/** Prepares picked, pasted, or dropped files for an annotation comment.
 *  Looks up localPaths once for the full batch (preserving exact-count matching with the macOS host
 *  when mixed images and videos arrive together), deduplicates twin clipboard/dropped images, links
 *  videos (with host poster + key frames when available), decodes images inline (with local path or
 *  upload fallback), and falls back to upload for remote/Cloud chats. */
export async function prepareAnnotationAttachments(
  files: File[],
  options: AnnotationAttachmentOptions,
): Promise<{ attachments: ComposerAttachment[]; errors: AttachmentError[]; notes: string[] }> {
  if (!files.length) return { attachments: [], errors: [], notes: [] };
  const gestureAt = options.gestureAt ?? Date.now();
  const ask = options.ask ?? callChipHost;
  const items = options.localPaths
    ? await settleWithin(options.localPaths(options.kind, files, gestureAt), LOCAL_PATHS_DEADLINE_MS)
    : undefined;
  const known = items && items.length !== files.length ? alignPaths(files, items) : items;

  const deduplicate = options.kind === "paste" || options.kind === "drop";
  const skip = Array.from({ length: files.length }, () => false);
  const seenImagePaths = new Set<string>();
  const pathlessIndices: number[] = [];
  files.forEach((file, index) => {
    const item = known?.[index];
    if (item) {
      if (deduplicate && !item.folder && isImageMedia(file)) {
        if (seenImagePaths.has(item.path)) skip[index] = true;
        else seenImagePaths.add(item.path);
      }
    } else {
      pathlessIndices.push(index);
    }
  });
  if (deduplicate && pathlessIndices.length > 1) {
    const pathless = pathlessIndices.map((index) => files[index]!);
    const unique = filesOnce(pathless);
    const kept = Array.isArray(unique) ? unique : await unique;
    let next = 0;
    for (const index of pathlessIndices) {
      if (kept[next] === files[index]) next++;
      else skip[index] = true;
    }
  }

  const ready: Array<ComposerAttachment | undefined> = Array.from({ length: files.length });
  const errors: AttachmentError[] = [];
  const notes: string[] = [];
  const pendingUploads: Array<{ index: number; file: File }> = [];

  await Promise.all(
    files.map(async (file, index) => {
      if (skip[index]) return;
      const knownItem = known?.[index];
      const localPath = knownItem && !knownItem.folder ? knownItem.path : undefined;

      if (isVideoFile(file)) {
        if (localPath) {
          ready[index] = await videoLinkOf(file, localPath, ask);
        } else if (options.upload) {
          pendingUploads.push({ index, file });
        } else {
          errors.push({ name: file.name || "file", reason: "unsupported" });
        }
        return;
      }

      if (isImageMedia(file)) {
        if (!options.takesImages) {
          errors.push({ name: file.name || "file", reason: "imagesUnsupported" });
          return;
        }
        const result = await readAttachment(file, true).catch((): AttachmentError => ({
          name: file.name || "file",
          reason: "unsupported",
        }));
        if (!("reason" in result)) {
          ready[index] = localPath
            ? { ...result, originalPath: localPath, originalName: file.name || result.name }
            : result;
          return;
        }
        if (localPath) {
          ready[index] = {
            ...linkAttachment(localPath, false),
            mimeType: fallbackMimeType(file),
            size: file.size,
          };
        } else if (options.upload) {
          pendingUploads.push({ index, file });
        } else {
          errors.push(result);
        }
        return;
      }

      const result = await readAttachment(file, options.takesImages).catch((): AttachmentError => ({
        name: file.name || "file",
        reason: "unsupported",
      }));
      if ("reason" in result) errors.push(result);
      else ready[index] = result;
    }),
  );

  if (pendingUploads.length && options.upload) {
    // Keep upload order aligned with original file order.
    pendingUploads.sort((a, b) => a.index - b.index);
    const uploaded = await options
      .upload(pendingUploads.map((entry) => entry.file))
      .catch((failure: unknown): UploadResult => ({
        error: failure instanceof Error ? failure.message : String(failure),
      }));
    pendingUploads.forEach(({ index, file }, at) => {
      const path = uploaded && "paths" in uploaded ? uploaded.paths[at] : undefined;
      if (path) {
        ready[index] = {
          ...savedAttachment(path, file.name),
          mimeType: fallbackMimeType(file),
          size: file.size,
        };
      } else if (uploaded && "error" in uploaded && uploaded.error) {
        if (!notes.includes(uploaded.error)) notes.push(uploaded.error);
      } else {
        errors.push({ name: file.name || "file", reason: "unsupported" });
      }
    });
  }

  return {
    attachments: ready.filter((item): item is ComposerAttachment => Boolean(item)),
    errors,
    notes,
  };
}

async function videoLinkOf(
  file: File,
  path: string,
  ask: (method: string, params: Record<string, unknown>) => Promise<unknown>,
): Promise<ComposerAttachment> {
  const link: ComposerAttachment = {
    ...linkAttachment(path, false),
    mimeType: fallbackMimeType(file),
    size: file.size,
  };
  if (!isVideoName(path)) return link;
  // The poster and frames are a nicety: a host that does not answer in time leaves the path link intact.
  const answer = await settleWithin(ask("video.info", { src: path }), VIDEO_INFO_DEADLINE_MS);
  const video = parseVideoInfo(answer);
  return video ? { ...link, video } : link;
}
