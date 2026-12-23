import { useContext, useState, type ReactNode } from "react";
import { AnchoredCard } from "../../../ui/Tooltip";
import { OpenableImage, ReplyImage } from "../chips/ReplyImage";
import { useHoverCard } from "../chips/useHoverCard";
import { PictureReads } from "./pictureReads";
import "./toolVisualPreview.css";
import { isStillVisual } from "./toolVisualPreviewModel";
/// `opened`: the row shows its images under it, so the small one at its edge steps aside. The wrapper
/// stays, so the row's button is the same element open or closed (its focus and its fold's anchor).
export function ToolVisualRow({
  sources,
  label,
  opened = false,
  children,
}: {
  sources: string[];
  label: string;
  opened?: boolean;
  children: ReactNode;
}) {
  const take = useContext(PictureReads);
  const source = sources.find(isStillVisual);
  if (take && sources.length > 0)
    return (
      <div
        ref={(node) => void (node && take(node, { sources, label }))}
        className="cv-tool-with-visual"
        data-visual={(source !== undefined && !opened) || undefined}
      >
        {children}
      </div>
    );
  if (!source) return <>{children}</>;
  return (
    <div className="cv-tool-with-visual">
      {children}
      {!opened && <ToolVisualPreview source={source} label={label} />}
    </div>
  );
}

/** The small picture at a call's edge and the card it has under the pointer. */
export function ToolVisualPreview({ source, label }: { source: string; label: string }) {
  const hover = useHoverCard();
  const [anchor, setAnchor] = useState<HTMLSpanElement | null>(null);
  // ReplyImage shares the host load with the existing output strip and preserves its path,
  // remote-image, provenance and permission rules. The portal mounts only while previewing.
  const picture = (thumb: boolean) =>
    source.startsWith("data:image/") ? (
      <OpenableImage src={source} alt={label} thumb={thumb} />
    ) : (
      <ReplyImage key={source} src={source} alt={label} thumb={thumb} hideMissing fallback={null} />
    );
  return (
    <>
      <span ref={setAnchor} className="cv-tool-visual" {...hover.trigger}>
        {picture(true)}
      </span>
      <AnchoredCard
        anchor={anchor}
        open={hover.open}
        className="ui-glass ui-glass-floats cv-tool-visual-card"
        side="top"
        interactive
        hoverBridgeId={hover.card["data-cmux-hover-bridge"]}
        onPointerEnter={hover.card.onPointerEnter}
        onPointerLeave={hover.card.onPointerLeave}
        ariaLabel={label}
      >
        <div className="cv-tool-visual-card__body" {...hover.card}>
          {hover.open && picture(false)}
          <span className="cv-tool-visual-card__caption">{label}</span>
        </div>
      </AnchoredCard>
    </>
  );
}
