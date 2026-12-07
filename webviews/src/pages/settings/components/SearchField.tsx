import { useCallback, useId, useRef } from "react";
import { Button } from "../../../ui/Button";
import { Input } from "../../../ui/Input";
import { focusRoute } from "../../../ui/focusRoute";
import { Icon } from "../icons";
import { t } from "../strings";
import { focusFirstRow } from "../keyboard";
import { useListKeys } from "../../../ui/useListKeys";
import { NARROW_SETTINGS } from "./SectionMenu";

/**
 * The search field (P5), focused when the page opens, the sidebar's full width. Esc clears the
 * query; a second Esc moves focus to the category list. Return reveals the first result.
 */
export function SearchField({
  query,
  onQuery,
  onSubmit,
  onStep,
  onRest,
}: {
  query: string;
  onQuery: (query: string) => void;
  onSubmit: () => void;
  /** Steps through live sidebar search results while typing; returns true when handled. */
  onStep?: (delta: -1 | 1) => boolean;
  /** The field lost focus: the page keeps the search in its URL. */
  onRest?: () => void;
}) {
  const searchId = useId();
  const inputRef = useRef<HTMLInputElement | null>(null);
  const attachInput = useCallback((element: HTMLInputElement | null) => {
    inputRef.current = element;
    element?.focus();
  }, []);
  // `app.keyStyle` (the page's rows, SettingsApp): Vim's Esc and Emacs' Ctrl-G give the keyboard
  // to the rows, as Down does; Emacs' Ctrl-N is Down. Without a row Esc does what it did.
  const styleKeys = useListKeys({
    onCommand: (command, event) => {
      if (command === "list.next" && onStep?.(1)) return true;
      if (command === "list.previous" && onStep?.(-1)) return true;
      if (command !== "list.leave" && command !== "list.next") return false;
      return focusFirstRow((event.target as Element).ownerDocument);
    },
  });
  return (
    <div className="search-bar">
      <label className="search" htmlFor={searchId} data-has-query={query ? "" : undefined}>
        <Icon name="search" />
        <Input
          id={searchId}
          size="lg"
          ref={attachInput}
          className="field search-input"
          type="search"
          data-settings-search=""
          value={query}
          placeholder={t("settingsPage.search")}
          aria-label={t("settingsPage.search")}
          spellCheck={false}
          onChange={(event) => onQuery(event.currentTarget.value)}
          onBlur={onRest}
          onKeyDown={(event) => {
            if (
              (event.key === "ArrowDown" || event.key === "ArrowUp") &&
              !event.metaKey &&
              !event.ctrlKey &&
              !event.altKey
            ) {
              if (onStep?.(event.key === "ArrowDown" ? 1 : -1)) {
                event.preventDefault();
                event.stopPropagation();
                return;
              }
            }
            styleKeys(event);
            if (event.defaultPrevented) return;
            if (event.key === "Escape") {
              event.preventDefault();
              if (query) onQuery("");
              else {
                // The shown category's sidebar link, or in a narrow pane (layout.css) the categories'
                // pop-up button, which stands for the hidden list.
                const doc = event.currentTarget.ownerDocument;
                const narrow = doc.defaultView?.matchMedia?.(NARROW_SETTINGS).matches === true;
                const current = doc.querySelector<HTMLElement>(
                  narrow ? ".section-menu-button" : ".section-list .section-link[aria-current]",
                );
                focusRoute(current, "person", "Escape from Settings search to the current sidebar link");
              }
            } else if (event.key === "Enter") {
              event.preventDefault();
              onSubmit();
            }
          }}
        />
        {query !== "" && (
          <Button
            bare
            type="button"
            className="search-clear"
            aria-label={t("settingsPage.search")}
            tabIndex={-1}
            onMouseDown={(event) => event.preventDefault()}
            onClick={() => {
              onQuery("");
              inputRef.current?.focus();
            }}
          >
            <Icon name="xmark" />
          </Button>
        )}
      </label>
    </div>
  );
}
