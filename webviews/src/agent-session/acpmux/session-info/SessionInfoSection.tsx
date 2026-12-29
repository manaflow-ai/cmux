// One Session Info section: its title with a disclosure triangle and a one-line value on the right
// (a count, a percent), folding its body. Without `onOpenChange` the head is plain text (Context
// before the agent reports usage), or with `onActivate` one button (Context, which opens the
// composer's context card). With `icon`, the head starts with it, so a section that is one
// line lines up with the rows above it (the rail's top block, SessionInfo.tsx `RAIL_LAYOUT`).
// `bare` draws the body alone, with no head: rows that need no title over them. Inside the panel's
// list (SessionInfoGroup.tsx) it also has the six-dot handle that moves it anywhere in the panel, in the
// gutter left of its head's title, one grid gap before it (sessionInfo.css). The head is plain
// text and a chevron with no fill; its chevron is one glyph that turns a quarter as the section folds.
import type { ReactNode } from "react";
import { Disclosure } from "../../../ui/Disclosure";
import { useT } from "../i18n";
import { Icon } from "../icons/Icon";
import { rowIconSize } from "../icons/iconSize";
import { useReorder } from "./sessionInfoGroupModel";
import { movable } from "./sectionOrder";
import type { SessionInfoSectionId } from "./sessionInfoState";

const ROW_ICON = rowIconSize(12);

/// The shared whole-row fold used by every expandable list in Session Info. Keeping the button
/// here makes its keyboard semantics and visual contract available to new sections (Sources, etc.).
export function SessionInfoFold({
  open,
  onToggle,
  className,
  children,
}: {
  open: boolean;
  onToggle: () => void;
  className?: string;
  children: ReactNode;
}) {
  return (
    <button
      type="button"
      className={className ? `acpmux-session-info-fold ${className}` : "acpmux-session-info-fold"}
      aria-expanded={open}
      onClick={onToggle}
    >
      {children}
    </button>
  );
}

/// Six dots, drawn here (the icon pack has no grip glyph): two across and three down, 4px apart with
/// 1.5px dots, the reference panel's size, in the gutter left of the head's title, ending one grid gap
/// before it (sessionInfo.css; Leo, 2026-11-06: "I do not like the layout and proportion of the dragger";
/// Lawrence, 2026-11-15: "move the grabber dots to left, we have space on the left of the text").
const GRIP_DOTS = [
  { x: 0.75, y: 0.75 },
  { x: 4.75, y: 0.75 },
  { x: 0.75, y: 4.75 },
  { x: 4.75, y: 4.75 },
  { x: 0.75, y: 8.75 },
  { x: 4.75, y: 8.75 },
] as const;

function ReorderHandle({ id, title }: { id: SessionInfoSectionId; title: string }) {
  const reorder = useReorder();
  const t = useT();
  if (!reorder || !movable(id)) return null;
  return (
    <button
      type="button"
      className="acpmux-session-info-section__handle"
      aria-label={t("sessionInfo.reorderSection", { section: title })}
      aria-keyshortcuts="ArrowUp ArrowDown"
      onPointerDown={(event) => reorder.start(id, event)}
      onKeyDown={(event) => {
        if (event.key !== "ArrowUp" && event.key !== "ArrowDown") return;
        if (event.defaultPrevented || event.nativeEvent.isComposing || event.keyCode === 229) return;
        if (event.metaKey || event.ctrlKey || event.altKey || event.shiftKey) return;
        event.preventDefault();
        reorder.step(id, event.key === "ArrowUp" ? -1 : 1);
      }}
    >
      <svg width="5.5" height="9.5" viewBox="0 0 5.5 9.5" aria-hidden="true">
        {GRIP_DOTS.map(({ x, y }) => (
          <circle key={`${x}-${y}`} cx={x} cy={y} r="0.75" fill="currentColor" />
        ))}
      </svg>
    </button>
  );
}

export function SessionInfoSection({
  id,
  title,
  open,
  onOpenChange,
  meta,
  icon,
  bare = false,
  onActivate,
  activateLabel,
  children,
}: {
  id: string;
  title: string;
  open: boolean;
  onOpenChange?: (open: boolean) => void;
  meta?: ReactNode;
  icon?: string;
  bare?: boolean;
  /// With no fold, the head is one button that does this (Context's opens the composer's context card).
  onActivate?: () => void;
  /// The button's accessible name, when its title and value are not enough.
  activateLabel?: string;
  children?: ReactNode;
}) {
  const head = (foldable: boolean) => (
    <>
      {icon && (
        <Icon name={icon} size={ROW_ICON} row fit className="acpmux-session-info-section__icon acpmux-row-glyph" />
      )}
      <span className="acpmux-session-info-section__title">{title}</span>
      {foldable && <Icon name="disclosure.collapsed" size={12} className="acpmux-session-info-section__fold" />}
      {meta && <span className="acpmux-session-info-section__meta">{meta}</span>}
    </>
  );
  const dragging = useReorder()?.dragging === id;
  return (
    <section
      className="acpmux-session-info-section"
      data-section={id}
      data-bare={bare || undefined}
      data-dragging={dragging || undefined}
      aria-label={title}
    >
      <ReorderHandle id={id as SessionInfoSectionId} title={title} />
      {bare ? (
        children
      ) : onOpenChange ? (
        <Disclosure
          label={head(true)}
          open={open}
          onOpenChange={onOpenChange}
          className="acpmux-session-info-section__disclosure"
        >
          {children}
        </Disclosure>
      ) : onActivate ? (
        <button
          type="button"
          className="acpmux-session-info-section__head acpmux-session-info-section__head--button"
          aria-label={activateLabel}
          aria-haspopup="dialog"
          onClick={onActivate}
        >
          {head(false)}
        </button>
      ) : (
        <div className="acpmux-session-info-section__head">{head(false)}</div>
      )}
    </section>
  );
}
