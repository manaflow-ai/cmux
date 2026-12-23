import { useT } from "../i18n";
import { ForeignFileRef } from "../chips/LinkChips";
import { OpenableImage, ReplyImage } from "../chips/ReplyImage";
import { ImageIcon } from "./icons";
import { linkLabel, renderInline, type InlineOptions } from "./inlineMarkdown";
import { imageLabelOptions, inlineImageLook } from "./inlineImageLook";

/// `![alt](src)`: a data URL image draws inline, and a click opens it in the image viewer; a web
/// image the pane cannot load draws as a link to it, named by its alt text or file name.
export function InlineImage({ source, opts }: { source: string; opts: InlineOptions }) {
  const look = inlineImageLook(source, opts);
  if (look.is === "oversized") return <OversizedImage alt={look.alt} opts={opts} />;
  if (look.is === "data") return <OpenableImage src={look.src} alt={look.alt} thumb />;
  if (look.is === "foreign") return <ForeignFileRef id={look.id} />;
  const { src, alt: altText, name, href } = look;
  const labelOpts = imageLabelOptions(opts);
  const fallback = !href ? (
    <span className="cv-link is-image">
      <ImageIcon size={16} className="cv-link__icon" />
      {linkLabel(name, labelOpts)}
    </span>
  ) : (
    <a className="cv-link is-image" href={href} rel="noreferrer">
      <ImageIcon size={16} className="cv-link__icon" />
      {linkLabel(name, labelOpts)}
    </a>
  );
  // A file inside the session's folders, or a web image, loads through the host (D5).
  return <ReplyImage src={src} alt={altText} fallback={fallback} thumb />;
}

/// A data URL image over MAX_DATA_URL_LENGTH: its alt text (or "Image too large to show") with the
/// image mark, never the URL itself.
function OversizedImage({ alt, opts }: { alt: string; opts: InlineOptions }) {
  const t = useT();
  return (
    <span
      className="cv-link is-image"
      /* tooltip-allow: why the image does not show */ title={t("markdown.imageTooLarge")}
    >
      <ImageIcon size={16} className="cv-link__icon" />
      {alt
        ? renderInline(alt, { ...opts, githubRepository: undefined, linkGithubReferences: false, claims: undefined })
        : t("markdown.imageTooLarge")}
    </span>
  );
}
