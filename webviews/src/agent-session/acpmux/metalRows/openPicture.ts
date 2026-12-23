// A press in the app on a picture it draws: the page's viewer opens on it (conversation/ImageViewer.tsx), with the words
// and the file the reply gave it. The viewer draws the bytes the page has; a picture the page has not drawn itself (its
// own copy of the row is off its screen) is read from the host first, as the page's own drawing would.
import { callChipHost } from "../chips/host";
import { loaded, loadedImageSrc } from "../chips/replyImageModel";
import type { ImageViewerContext } from "../conversation/imageViewerContext";
import type { ContextType } from "react";
import type { MetalPicture } from "./md/schema";

type Open = NonNullable<ContextType<typeof ImageViewerContext>>;

/** The picture with `src` in what a row draws, wherever it stands: in a line, a row of them, a list, a quote, under a call. */
function pictureIn(md: unknown, src: string): MetalPicture | undefined {
  if (typeof md !== "object" || md === null) return undefined;
  if ("src" in md && md.src === src) return md as MetalPicture;
  for (const part of Object.values(md)) {
    const found = pictureIn(part, src);
    if (found) return found;
  }
  return undefined;
}

export type ReadPicture = { src: string; alt: string; path?: string };

/** The bytes of the picture `src` of what a row draws, and its words. A clip plays where it is, and has none. */
export async function readPicture(src: string, md: unknown): Promise<ReadPicture | undefined> {
  const { alt = "", path, kind } = pictureIn(md, src) ?? {};
  if (kind) return undefined;
  const known = src.startsWith("data:") ? src : loadedImageSrc(src);
  if (known) return { src: known, alt, path };
  const answer = (await callChipHost("image.load", { src })) as { src?: unknown } | undefined;
  if (typeof answer?.src !== "string" || !answer.src.startsWith("data:image/")) return undefined;
  loaded.set(src, answer.src);
  return { src: answer.src, alt, path };
}

export async function openPicture(src: string, md: unknown, open: Open): Promise<void> {
  const picture = await readPicture(src, md);
  if (picture) open(picture.src, picture.alt, picture.path);
}
