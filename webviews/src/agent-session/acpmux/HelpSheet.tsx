import { useCallback, useContext, useLayoutEffect, useMemo, useRef, useState } from "react";
import { HELP_SECTIONS, helpRows, searchHelp, type HelpRow } from "./composerHelp";
import { focusRoute } from "../../ui/focusRoute";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import { useT } from "./i18n";
import { ShortcutsContext } from "./shortcuts";
import { KeyHint } from "../../ui/KeyHint";
import { Listbox } from "../../ui/Listbox";
import { usePopupSettle } from "../../ui/popupSettle";
import type { SlashCommand } from "./slashCommands";

const SECTION_LABEL_BY_ID = new Map(HELP_SECTIONS.map((section) => [section.id, section.label] as const));
const getHelpRowKey = (row: HelpRow) => row.id;
const helpRowTextValue = (row: HelpRow) => row.title;
const getHelpItemId = (_: HelpRow, index: number) => `acpmux-help-${index}`;
const helpRowAttributes = (row: HelpRow) => ({ "data-help-kind": row.kind });

/**
 * `/help` (composerHelp.ts): the composer's commands, skills and keys in one searchable list, drawn
 * where the `/` list draws (ComposerListLayer: above the box, its corners and glass) and in its row
 * type, with a quiet label over each group. Typing searches; the arrows move; Return on a command
 * writes `/name ` into the prompt; Escape closes and gives the prompt the keyboard back. A key row
 * only says its key.
 */
export function HelpSheet({
  commands,
  onInsert,
  onClose,
}: {
  commands: readonly SlashCommand[] | undefined;
  onInsert(command: SlashCommand): void;
  onClose(): void;
}) {
  const t = useT();
  const shortcuts = useContext(ShortcutsContext);
  const [query, setQuery] = useState("");
  const [active, setActive] = useState(0);
  const search = useRef<HTMLInputElement>(null);
  const list = useRef<HTMLDivElement>(null);
  // Opens at its final size and keeps it while the commands arrive; typing in its search frees the box
  // (ui/popupSettle.ts).
  const settle = usePopupSettle<HTMLDivElement>();
  const all = useMemo(() => helpRows(commands, shortcuts, t), [commands, shortcuts, t]);
  const rows = useMemo(() => searchHelp(all, query), [all, query]);
  const at = Math.min(active, Math.max(0, rows.length - 1));
  useLayoutEffect(() => {
    const input = search.current;
    if (!input) return;
    if (!isPageHidden(input.ownerDocument)) {
      void focusRoute(input, "person", "/help opened: its search");
      return;
    }
    const stop = onPageVisibilityChange((hidden) => {
      if (hidden) return;
      stop();
      void focusRoute(search.current, "person", "/help opened: its search");
    }, input.ownerDocument);
    return stop;
  }, []);

  const pick = (row: HelpRow | undefined): void => {
    if (row?.kind === "command") onInsert(row.command);
  };
  const onKeyDown = (event: React.KeyboardEvent<HTMLInputElement>) => {
    if (
      event.defaultPrevented ||
      event.nativeEvent.isComposing ||
      event.keyCode === 229 ||
      event.metaKey ||
      event.ctrlKey ||
      event.altKey ||
      event.shiftKey
    )
      return;
    if (event.key === "ArrowDown" || event.key === "ArrowUp") {
      event.preventDefault();
      if (!rows.length) return;
      const step = event.key === "ArrowDown" ? 1 : -1;
      setActive((at + step + rows.length) % rows.length);
    } else if (event.key === "Enter") {
      event.preventDefault();
      event.stopPropagation();
      pick(rows[at]);
    } else if (event.key === "Escape") {
      event.preventDefault();
      event.stopPropagation();
      onClose();
    }
  };

  // Each group's label sits above its first row, outside the option itself so the highlight pill
  // wraps only the option row and keeps every row on `--ui-row-height`.
  const firstLabelById = useMemo(() => {
    const map = new Map<string, (typeof HELP_SECTIONS)[number]["label"]>();
    const seen = new Set<HelpRow["section"]>();
    for (let i = 0; i < rows.length; i += 1) {
      const row = rows[i]!;
      if (seen.has(row.section)) continue;
      const label = SECTION_LABEL_BY_ID.get(row.section);
      if (!label) continue;
      seen.add(row.section);
      map.set(row.id, label);
      if (seen.size === SECTION_LABEL_BY_ID.size) break;
    }
    return map;
  }, [rows]);
  const renderGroupHeader = useCallback(
    (row: HelpRow) => {
      const label = firstLabelById.get(row.id);
      return label ? <div className="ui-menu-group-label acpmux-help-label">{t(label)}</div> : undefined;
    },
    [firstLabelById, t],
  );
  return (
    // oxlint-disable-next-line jsx-a11y/no-static-element-interactions -- keeps focus in the search input when clicking non-input popup chrome
    <div
      ref={settle}
      className="ui-popup ui-glass acpmux-slash-menu acpmux-help-sheet"
      data-cmux-component="HelpSheet"
      // host-glass-allow: drawn in the `/` list's place and material (SlashMenu, on the web_floating backlog); they move to host glass together.
      onMouseDown={(event) => {
        // Keep focus in the search input when clicking non-input chrome (headers, padding, empty state)
        // while letting scrollbar drags on the list container behave normally.
        if (event.target === search.current || isPageHidden(event.currentTarget.ownerDocument)) return;
        const scroller = list.current;
        if (scroller && event.target === scroller) {
          const rect = scroller.getBoundingClientRect();
          if (event.clientX >= rect.left + scroller.clientWidth || event.clientY >= rect.top + scroller.clientHeight) {
            return;
          }
        }
        event.preventDefault();
      }}
    >
      <input
        ref={search}
        className="acpmux-help-search"
        type="search"
        aria-controls="acpmux-help-list"
        aria-activedescendant={rows.length ? `acpmux-help-${at}` : undefined}
        aria-label={t("help.search")}
        placeholder={t("help.search")}
        value={query}
        onChange={(event) => {
          setQuery(event.target.value);
          setActive(0);
        }}
        onKeyDown={onKeyDown}
        onBlur={(event) => {
          // A click on a row keeps the sheet; focus leaving the sheet closes it.
          const next = event.relatedTarget as Node | null;
          if (!next || !event.currentTarget.parentElement?.contains(next)) onClose();
        }}
      />
      <Listbox
        listRef={list}
        items={rows as readonly HelpRow[]}
        getKey={getHelpRowKey}
        textValue={helpRowTextValue}
        label={t("help.title")}
        autoFocus={false}
        activeIndex={at}
        onActiveIndexChange={setActive}
        onOpen={(row: HelpRow) => pick(row)}
        getItemId={getHelpItemId}
        id="acpmux-help-list"
        className="acpmux-help-list"
        rowClassName="acpmux-slash-row acpmux-help-row"
        itemAttributes={helpRowAttributes}
        empty={<div className="acpmux-slash-empty">{t("help.none")}</div>}
        renderGroupHeader={renderGroupHeader}
        renderItem={(row) => (
          <>
            <span className="acpmux-slash-name">{row.title}</span>
            {row.kind === "command" ? (
              <>
                {row.hint && <span className="acpmux-slash-hint">{row.hint}</span>}
                {row.detail && <span className="acpmux-slash-description">{row.detail}</span>}
                {row.tag && <span className="acpmux-slash-source">{row.tag}</span>}
              </>
            ) : (
              <span className="acpmux-help-keys">
                {row.keys.split(" ").map((key, n) => (
                  <KeyHint key={`${n}:${key}`} keys={key} />
                ))}
              </span>
            )}
          </>
        )}
      />
    </div>
  );
}
