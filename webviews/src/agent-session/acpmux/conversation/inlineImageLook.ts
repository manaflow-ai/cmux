// What `![alt](src)` is before the host is asked, for the image (InlineImage.tsx) and for the rows the app's
// Metal transcript draws (metalRows/md/pictures.ts).
import { foreignFileId } from "../chips/paths";
import { safeHref } from "../model";
import { restoreCodes, type InlineOptions } from "./inlineMarkdown";
import { DATA_REF, INLINE_IMAGE, MAX_DATA_URL_LENGTH, OVERSIZED_DATA_URL } from "./markdownModel";

export type InlineImageLook =
  /// A data URL too large to draw: its alt text as written.
  | { is: "oversized"; alt: string }
  | { is: "data"; src: string; alt: string }
  /// An image only its provider opens (`sediment://…`): named as that, never a broken image.
  | { is: "foreign"; id: string }
  /// A file or a web image, which the host loads; else a link (`href`) or plain words named `name`.
  | { is: "image"; src: string; alt: string; name: string; href: string | undefined };

export function inlineImageLook(source: string, opts: InlineOptions): InlineImageLook {
  const [, alt = "", written = ""] = source.match(/^!\[([^\]]*)\]\((.+)\)$/) ?? [];
  const src = written.startsWith(DATA_REF) ? (opts.dataRefs?.[Number(written.slice(DATA_REF.length))] ?? "") : written;
  if (opts.overBudget?.has(src)) return { is: "oversized", alt };
  if (src === OVERSIZED_DATA_URL || (INLINE_IMAGE.test(src) && src.length > MAX_DATA_URL_LENGTH))
    return { is: "oversized", alt };
  if (INLINE_IMAGE.test(src)) return { is: "data", src, alt: restoreCodes(alt, opts) };
  const id = foreignFileId(src);
  if (id) return { is: "foreign", id };
  const name = alt || src.split(/[?#]/)[0]!.split("/").filter(Boolean).at(-1) || src;
  return { is: "image", src, alt: restoreCodes(alt, opts), name, href: safeHref(src) || undefined };
}

/// The options a drawn image's name is read with: its words are its label, no link or chip of their own.
export const imageLabelOptions = (opts: InlineOptions): InlineOptions => ({
  ...opts,
  githubRepository: undefined,
  linkGithubReferences: false,
  started: undefined,
  claims: undefined,
});
