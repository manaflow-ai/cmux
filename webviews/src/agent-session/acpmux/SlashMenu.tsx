import { observeElementsResize } from "../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import React, { useLayoutEffect, useRef, useState } from "react";
import { flushSync } from "react-dom";
import { useEscapingList } from "../../ui/popupHost";
import { Listbox } from "../../ui/Listbox";
import { useComposerListBox } from "./backdropLayerModel";
import { BoltIcon } from "./BoltIcon";
import { COMPOSER_LABELS } from "./composerModel";
import { useT } from "./i18n";
import { useToolMentionTiles } from "./toolMentionTileStore";
import { Icon } from "./icons/Icon";
import { shownName, type SlashCommand, type SlashMatch, isFastCommand } from "./slashCommands";
import {
  SLASH_MAX_VIEWPORT_PX,
  SLASH_ROW_PX,
  slashActiveAfterScroll,
  slashScrollForActive,
  slashViewport,
} from "./slashViewport";

/**
 * The composer's `/` list, the one New Tab's box and the agent chat's composer both open: one line
 * per command: its name (its typed letters bold), what it does in the quiet second tone, and, dim at
 * its end, where it comes from (cmux, a skill, a prompt, an extension) when the list holds more than
 * one source. The highlighted row also shows its arguments (Leo 2026-11-22, bringing descriptions
 * back on every row: "when you do /, it's ... lonely when you see a field of empty" names).
 * At most 8 rows show before it scrolls (styles.css, slashViewport.ts). Its layer (backdropLayer.tsx
 * ComposerListLayer) stands it beside the box on the side with room, in the box's corners; in the
 * host's native panel past the window's edge, where a pane is too short for a few rows, a row reads
 * "/name <args> — what it does".
 */
export function SlashMenu({
  matches,
  active,
  empty,
  fast,
  onHover,
  onPick,
  mark = "/",
}: {
  /** What the rows' names start with: the typed menu's own mark (`/`, Codex's `$`, the plugins' `@`). */
  mark?: "/" | "$" | "@";
  matches: SlashMatch[];
  active: number;
  empty: string;
  /// The chat's fast mode, which the /fast row's sentence follows (undefined: not reported).
  fast?: "on" | "off";
  onHover(index: number): void;
  onPick(command: SlashCommand): void;
}) {
  const t = useT();
  useToolMentionTiles();
  const list = useRef<HTMLDivElement>(null);
  // Above the composer's box, or past the window's edge when the pane has no room there (cx-6k6cg).
  // The list draws out of the box (backdropLayer.tsx): the box is what it stands beside.
  const box = useComposerListBox();
  // The full match list owns keyboard ranking. Only a bounded viewport gets DOM nodes.
  const virtual = matches.length > 40;
  const [scrollTop, setScrollTop] = useState(0);
  const [viewportPx, setViewportPx] = useState(SLASH_MAX_VIEWPORT_PX);
  const [rowPx, setRowPx] = useState(SLASH_ROW_PX);
  const wantedTop = virtual ? slashScrollForActive(active, matches.length, scrollTop, viewportPx, rowPx) : 0;
  const view = slashViewport(matches.length, wantedTop, viewportPx, rowPx);

  // Above the composer, or past the window's edge when the pane has no room there (cx-6k6cg).
  // The escape follows the glass shell; the rows' viewport (list) is what scrolls and fades.
  const escape = useEscapingList("top", 6, undefined, box, true);
  // The menu may be squeezed below its CSS cap (8 rows) in a short pane.
  useLayoutEffect(() => {
    const node = list.current;
    if (!node || !virtual) return;
    let lastHeight: number | undefined;
    let lastRow: number | undefined;
    const read = () => {
      if (node.clientHeight <= 0) return undefined;
      const css = node.ownerDocument.defaultView?.getComputedStyle(node);
      const padding = (parseFloat(css?.paddingTop ?? "0") || 0) + (parseFloat(css?.paddingBottom ?? "0") || 0);
      const height = Math.max(1, node.clientHeight - padding);
      const row = node.querySelector<HTMLElement>(".acpmux-slash-row");
      const measuredRow = row?.getBoundingClientRect().height ?? 0;
      const nextRow = measuredRow > 0 && Number.isFinite(measuredRow) ? measuredRow : undefined;
      return { height, nextRow };
    };
    const initial = read();
    if (initial) {
      lastHeight = initial.height;
      setViewportPx((old) => (old === initial.height ? old : initial.height));
      if (initial.nextRow !== undefined) {
        lastRow = initial.nextRow;
        const measuredRow = initial.nextRow;
        setRowPx((old) => (Math.abs(old - measuredRow) < 0.5 ? old : measuredRow));
      }
    }
    const row = node.querySelector<HTMLElement>(".acpmux-slash-row");
    const doc = node.ownerDocument;
    let pending = false;
    const planCommit = (next: { height: number; nextRow: number | undefined }) => {
      const heightChanged = next.height !== lastHeight;
      const rowChanged =
        next.nextRow !== undefined && (lastRow === undefined || Math.abs(lastRow - next.nextRow) >= 0.5);
      if (!heightChanged && !rowChanged) return undefined;
      if (heightChanged) lastHeight = next.height;
      if (rowChanged) lastRow = next.nextRow;
      return () => {
        if (heightChanged) setViewportPx((old) => (old === next.height ? old : next.height));
        if (rowChanged && next.nextRow !== undefined) {
          const measuredRow = next.nextRow;
          setRowPx((old) => (Math.abs(old - measuredRow) < 0.5 ? old : measuredRow));
        }
      };
    };
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (!hidden && pending) {
        pending = false;
        const next = read();
        if (!next) return;
        planCommit(next)?.();
      }
    }, doc);
    const stopResize = observeElementsResize([node, row], () => {
      if (isPageHidden(doc)) {
        pending = true;
        return;
      }
      const next = read();
      if (!next) return;
      const commit = planCommit(next);
      if (!commit) return;
      return () => {
        flushSync(commit);
      };
    });
    return () => {
      stopVisibility();
      stopResize();
    };
  }, [virtual, matches.length]);

  // Leaving virtual mode clears any prior scroll offset so re-entering it starts fresh.
  if (!virtual && scrollTop !== 0) setScrollTop(0);

  useLayoutEffect(() => {
    const node = list.current;
    if (!node) return;
    if (virtual) {
      if (Math.abs(node.scrollTop - view.scrollTop) > 0.5) node.scrollTop = view.scrollTop;
      setScrollTop((prev) => (Math.abs(prev - view.scrollTop) > 0.5 ? view.scrollTop : prev));
      return;
    }
  }, [virtual, view.scrollTop]);

  const describe = (match: SlashMatch) =>
    isFastCommand(match.command)
      ? t(
          fast === "on"
            ? "composer.slashFastOff"
            : fast === "off"
              ? "composer.slashFastOn"
              : "composer.slashFastToggle",
        )
      : match.command.descriptionKey
        ? t(match.command.descriptionKey)
        : match.command.description;

  // Where a command comes from, one word; none for the agent's own commands.
  const sourceTag = ({ command }: SlashMatch) =>
    !command.source || command.source === "agent"
      ? ""
      : command.source === "skill"
        ? t("composer.slashSkill")
        : command.source === "prompt"
          ? t("composer.slashPrompt")
          : command.source === "saved"
            ? t("composer.slashSaved")
            : command.source === "extension"
              ? (command.extension ?? "cmux")
              : "cmux";
  // A tag every row shares tells no row apart: the tags show only for a list of more than one source.
  let tagged = false;
  if (matches.length > 1) {
    const firstTag = sourceTag(matches[0]!);
    for (let i = 1; i < matches.length; i += 1) {
      if (sourceTag(matches[i]!) !== firstTag) {
        tagged = true;
        break;
      }
    }
  }

  // A native select or datalist cannot hold the matched-name bolding and descriptions.
  return (
    <Listbox
      listRef={list}
      shellRef={escape}
      items={matches}
      // The text a row writes too: an extension's `/browser-use` and the built-in Browser Use row share a name.
      getKey={(match) => `${match.command.source ?? "agent"}:${match.command.name}:${match.command.insert ?? ""}`}
      textValue={(match) => match.command.label ?? shownName(match.command)}
      label={t(COMPOSER_LABELS.commands)}
      autoFocus={false}
      activeIndex={active}
      onActiveIndexChange={onHover}
      onOpen={(match) => onPick(match.command)}
      getItemId={(_, index) => `acpmux-slash-${index}`}
      shellClassName="ui-popup ui-glass acpmux-slash-menu"
      id="acpmux-slash-menu"
      rowClassName="acpmux-slash-row"
      empty={<div className="acpmux-slash-empty">{empty}</div>}
      window={virtual ? view : undefined}
      itemAttributes={(_, index) => ({
        "aria-posinset": String(index + 1),
        "aria-setsize": String(matches.length),
      })}
      onScroll={
        virtual
          ? (event) => {
              const top = event.currentTarget.scrollTop;
              setScrollTop(top);
              const next = slashViewport(matches.length, top, viewportPx, rowPx);
              const selected = slashActiveAfterScroll(active, matches.length, next);
              if (selected !== active) onHover(selected);
            }
          : undefined
      }
      // The row's own `highlighted`, not `active`: a renderItem that read `active` would change with
      // every highlight move (a scroll moves it), and every drawn row would draw again.
      renderItem={(match, _index, highlighted) => {
        // The harness's /fast reads as ChatGPT's Fast row: bolt, name, current mode.
        const fastRow = isFastCommand(match.command);
        const fastName = fastRow ? t("picker.tierFast") : "";
        const tag = !match.command.label && tagged ? sourceTag(match) : "";
        const description = describe(match);
        return (
          <>
            {fastRow && (
              <span className="acpmux-slash-icon">
                <BoltIcon size={14} />
              </span>
            )}
            {match.command.icon && (
              <span className="acpmux-mention-icon" aria-hidden="true">
                {match.command.image ? (
                  <img
                    className="acpmux-tool-image"
                    src={match.command.image}
                    width={14}
                    height={14}
                    alt=""
                    draggable={false}
                  />
                ) : (
                  <Icon name={match.command.icon} size={14} />
                )}
              </span>
            )}
            <span className="acpmux-slash-name">
              {match.command.label ? (
                match.command.label
              ) : fastRow ? (
                // The typed letters stay bold where the shown name spells the command (English).
                fastName.toLowerCase() === match.command.name.toLowerCase() ? (
                  <Highlighted name={fastName} ranges={match.ranges} />
                ) : (
                  fastName
                )
              ) : (
                <>
                  {mark}
                  <Highlighted name={shownName(match.command)} ranges={match.ranges} />
                </>
              )}
            </span>
            {highlighted && !fastRow && match.command.hint && (
              <>
                {" "}
                <span className="acpmux-slash-hint">{match.command.hint}</span>
              </>
            )}
            {tag && (
              <span className="acpmux-slash-source" data-popup-skip>
                {tag}
              </span>
            )}
            {description && (
              <span className="acpmux-slash-description" data-popup-detail>
                {description}
              </span>
            )}
          </>
        );
      }}
    />
  );
}

function Highlighted({ name, ranges }: { name: string; ranges: [number, number][] }) {
  const parts: React.ReactNode[] = [];
  let at = 0;
  for (const [start, end] of ranges) {
    if (start > at) parts.push(name.slice(at, start));
    parts.push(<mark key={start}>{name.slice(start, end)}</mark>);
    at = end;
  }
  if (at < name.length) parts.push(name.slice(at));
  return <>{parts}</>;
}
