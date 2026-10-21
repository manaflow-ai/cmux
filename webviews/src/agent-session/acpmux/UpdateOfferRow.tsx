// The model picker's update row (hq#2569 #12): "Claude Code 2.1.305 is available (you have
// 2.1.303)." with Update and Skip This Version. Resting the pointer on the text shows a compact
// card of what the pending versions bring (ChangelogCard.tsx); a click on it opens the whole
// changelog inline above the row, scrolled into view, with a link to the full changelog. A harness
// acpmux knows no changelog for keeps the plain row.
import { useEffect, useRef, useState } from "react";
import { HOVER_INTENT, useHoverIntent } from "../../ui/hoverIntent";
import { AnchoredCard } from "../../ui/Tooltip";
import { ChangelogCard, useChangelog } from "./ChangelogCard";
import type { UpdateOffer } from "./HarnessHealthNotice";
import { useT } from "./i18n";

export function UpdateOfferRow({
  offer,
  text,
  buttonClass,
  onUpdate,
}: {
  offer: UpdateOffer;
  text: string;
  /// The row's text buttons (ModelPicker `updateButton` with its fill).
  buttonClass: string;
  /// Update was pressed: start it and close the picker.
  onUpdate: () => void;
}) {
  const t = useT();
  const intent = useHoverIntent<HTMLElement>({ delay: HOVER_INTENT.cardDwell });
  const [expanded, setExpanded] = useState(false);
  const log = useChangelog(offer.changelog, expanded || intent.shown !== null);
  const entries = log.changelog?.entries.length ?? 0;
  const inline = useRef<HTMLDivElement>(null);
  useEffect(() => {
    if (expanded && entries > 0) inline.current?.scrollIntoView({ block: "nearest" });
  }, [expanded, entries]);
  // Known to have no changelog: the text is not a control.
  const none = !offer.changelog || (log.changelog !== undefined && entries === 0) || log.failed === true;
  return (
    <>
      {expanded && !none && (
        <div
          ref={inline}
          className="acpmux-mp-changelog max-h-60 flex-none overflow-y-auto border-t-[0.5px] border-edge px-2.5 py-2"
          aria-busy={log.loading || undefined}
        >
          {log.changelog ? (
            <ChangelogCard changelog={log.changelog} />
          ) : (
            <p className="m-0 text-detail text-muted">{t("changelog.loading")}</p>
          )}
        </div>
      )}
      <div className="acpmux-mp-update flex flex-none items-center gap-1 border-t-[0.5px] border-edge p-1.5 pl-2.5">
        {none ? (
          <span className="min-w-0 flex-1 truncate text-detail text-muted">{text}</span>
        ) : (
          <button
            type="button"
            className="acpmux-mp-update-notes min-w-0 flex-1 cursor-pointer truncate border-0 bg-transparent p-0 text-left font-[inherit] text-detail text-muted hover:text-fg"
            aria-expanded={expanded}
            title={t("changelog.whatsNew")}
            onPointerEnter={(event) => intent.hover(event.currentTarget)}
            onPointerLeave={() => intent.hover(null)}
            onClick={() => {
              intent.dismiss();
              setExpanded((open) => !open);
            }}
          >
            {text}
          </button>
        )}
        <button type="button" className={`acpmux-mp-update-run ${buttonClass}`} onClick={onUpdate}>
          {t("harness.update")}
        </button>
        <button type="button" className={`acpmux-mp-update-skip ${buttonClass}`} onClick={offer.skip}>
          {t("harness.skipVersion")}
        </button>
      </div>
      {!expanded && !none && log.changelog && entries > 0 && (
        <AnchoredCard
          anchor={intent.shown}
          side="top"
          instant={intent.instant}
          className="acpmux-changelog-card max-w-80"
        >
          <ChangelogCard changelog={log.changelog} compact />
        </AnchoredCard>
      )}
    </>
  );
}
