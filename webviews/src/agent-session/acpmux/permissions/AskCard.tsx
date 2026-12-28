// The parts every tool permission ask shares (Unified C2, Lucas 2026-11-29 lab
// outputs/2026-11-29-permission-menus): one ask card for the single card (PermissionCard.tsx) and the
// grouped panel (Panel.tsx). What the ask runs, edits or lists sits in one recessed well that scrolls
// at once (136 px for a command or a list, 204 px for a diff, 300 px after Expand), with a live fade at
// the edge that has more past it. The header's Expand shows only while the well holds more than it shows.
import { observeElementsResize } from "../../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { useLayoutEffect, useRef, useState, type ReactNode } from "react";
import { useT } from "../i18n";
import { Button } from "../../../ui/Button";
import { Tooltip } from "../../../ui/Tooltip";
import { Surface } from "../../../ui/surface/Surface";

export type AskWellKind = "code" | "diff" | "list";

type Fade = "top" | "bottom" | "both";

/// The recessed well: scrolls inside its own height, its top and bottom fading while more lies past them.
/// `onOverflow` hears whether the content is taller than the well, so the header offers Expand; pass a
/// stable function (a state setter).
export function AskWell({
  kind,
  expanded,
  onOverflow,
  id,
  label,
  children,
}: {
  kind: AskWellKind;
  expanded: boolean;
  onOverflow?(overflow: boolean): void;
  id?: string;
  label?: string;
  children: ReactNode;
}) {
  const scroller = useRef<HTMLDivElement>(null);
  const [fade, setFade] = useState<Fade>();
  useLayoutEffect(() => {
    if (scroller.current) scroller.current.scrollTop = 0;
  }, [id, kind]);
  useLayoutEffect(() => {
    const element = scroller.current;
    if (!element) return;
    let raf = 0;
    let lastOverflow: boolean | undefined;
    const measure = () => {
      const overflow = element.scrollHeight > element.clientHeight + 2;
      if (overflow !== lastOverflow) {
        lastOverflow = overflow;
        onOverflow?.(overflow);
      }
      if (!overflow) {
        setFade(undefined);
        return;
      }
      const atTop = element.scrollTop <= 2;
      const atBottom = element.scrollTop + element.clientHeight >= element.scrollHeight - 2;
      setFade(atTop && atBottom ? undefined : atTop ? "bottom" : atBottom ? "top" : "both");
    };
    const doc = element.ownerDocument;
    let pending = false;
    const schedule = () => {
      if (isPageHidden(doc)) {
        pending = true;
        return;
      }
      if (raf) return;
      if (typeof requestAnimationFrame !== "function") {
        measure();
        return;
      }
      raf = requestAnimationFrame(() => {
        raf = 0;
        if (isPageHidden(doc)) {
          pending = true;
          return;
        }
        measure();
      });
    };
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) {
        if (raf) {
          if (typeof cancelAnimationFrame === "function") cancelAnimationFrame(raf);
          raf = 0;
          pending = true;
        }
      } else if (pending) {
        pending = false;
        schedule();
      }
    }, doc);
    measure();
    element.addEventListener("scroll", schedule, { passive: true });
    // The content grows after mount (a diff paints in a later frame): the well itself keeps its height.
    const stopResize = observeElementsResize([element, element.firstElementChild], schedule);
    return () => {
      stopVisibility();
      if (raf && typeof cancelAnimationFrame === "function") cancelAnimationFrame(raf);
      element.removeEventListener("scroll", schedule);
      stopResize();
      if (lastOverflow) onOverflow?.(false);
    };
  }, [expanded, kind, onOverflow]);
  return (
    <Surface.Inset className="acpmux-ask-well" data-kind={kind} data-expanded={expanded ? "" : undefined}>
      <div ref={scroller} id={id} className="acpmux-ask-well-scroll" data-fade={fade} aria-label={label}>
        <div className="acpmux-ask-well-content">{children}</div>
      </div>
    </Surface.Inset>
  );
}

/// The header's Expand / Collapse: drawn only while the well holds more than it shows, or is open.
export function AskExpand({
  expanded,
  overflow,
  controls,
  onToggle,
}: {
  expanded: boolean;
  overflow: boolean;
  controls?: string;
  onToggle(): void;
}) {
  const t = useT();
  if (!expanded && !overflow) return null;
  return (
    <Button
      variant="ghost"
      size="sm"
      className="acpmux-ask-expand"
      aria-expanded={expanded}
      aria-controls={controls}
      onClick={onToggle}
    >
      {expanded ? t("permission.collapse") : t("permission.expand")}
    </Button>
  );
}

/// The header's title: the words, then a file's or command's name in the code face, then an edit's
/// line counts. The whole target (a full path) is its hover title.
export function AskTitle({
  text,
  code,
  full,
  added,
  removed,
}: {
  text?: string;
  code?: string;
  full?: string;
  added?: number;
  removed?: number;
}) {
  const stats = added !== undefined && removed !== undefined;
  const words = (
    <>
      {text}
      {text && code ? " " : null}
      {code && <span className="acpmux-ask-title-code">{code}</span>}
    </>
  );
  return (
    <>
      {/* The folder line is gone (Unified C2): the whole path is the title's tooltip. */}
      {full ? (
        <Tooltip label={full}>
          <span className="acpmux-ask-title-text">{words}</span>
        </Tooltip>
      ) : (
        <span className="acpmux-ask-title-text">{words}</span>
      )}
      {stats && (
        <span className="acpmux-ask-stats">
          <span className="acpmux-ask-stat-add">+{added}</span>
          <span className="acpmux-ask-stat-del">-{removed}</span>
        </span>
      )}
    </>
  );
}

/// The code a command well shows: the whole command, never cut, in the code face.
export function AskCode({ children }: { children: string }) {
  return (
    <pre className="acpmux-ask-code">
      <code>{children}</code>
    </pre>
  );
}

export type AskListRow = { key: string; icon: ReactNode; text: ReactNode; code?: boolean; title?: string };

/// A batch's requests in its well, one row each: the tool's glyph and what it asks.
export function AskList({ rows }: { rows: readonly AskListRow[] }) {
  return (
    <ul className="acpmux-ask-list">
      {/* visible-only-ok: one permission group's requests, a turn's tool calls at most, all on the card at once */}
      {rows.map((row) => (
        <li key={row.key} className="acpmux-ask-list-row">
          <span className="acpmux-ask-list-icon" aria-hidden="true">
            {row.icon}
          </span>
          {row.title ? (
            <Tooltip label={row.title}>
              <span className={row.code ? "acpmux-ask-list-text is-code" : "acpmux-ask-list-text"}>{row.text}</span>
            </Tooltip>
          ) : (
            <span className={row.code ? "acpmux-ask-list-text is-code" : "acpmux-ask-list-text"}>{row.text}</span>
          )}
        </li>
      ))}
    </ul>
  );
}
