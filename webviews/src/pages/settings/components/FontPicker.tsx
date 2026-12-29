// A font family choice (terminal, chat code, editor, Markdown code, the App Font): a button in the
// picked face and a popover to search the installed families (fixed-pitch ones, or every one for the
// App Font), each drawn in its own face. Recent fonts
// lead the list (fontPickerModel). It previews like the theme picker: the row the arrow keys
// highlight shows live in the app at once, a row the pointer rests on after DWELL_MS; Return or a
// click picks, Escape reverts. The popover floats over the rows, so opening it pushes no row down.
import { useEffect, useEffectEvent, useRef, useState } from "react";
import { Button } from "../../../ui/Button";
import { Combobox } from "../../../ui/Combobox";
import { Popover } from "../../../ui/Popover";
import { usePopoverTrigger } from "../../../ui/popoverTrigger";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { Icon } from "../icons";
import { t } from "../strings";
import { DEFAULT_FONT_ROW, fontFace, fontRows } from "../fontPickerModel";
import { DWELL_MS } from "./ThemePicker";

const EMPTY_RECENT: ReadonlySet<string> = new Set();

export function FontPicker({
  value,
  names,
  recent,
  labelId,
  disabled,
  title,
  defaultLabel,
  onPick,
  onPreview,
  face = fontFace,
}: {
  /** The picked family; null shows `defaultLabel`. */
  value: string | null;
  names: readonly string[];
  /** Fonts picked lately, newest first. */
  recent: readonly string[];
  labelId: string;
  disabled: boolean;
  /** The row's title, for the popover and its search field. */
  title: string;
  defaultLabel: string;
  /** Writes the choice (null resets); the live preview ends once the returned promise settles. */
  onPick(name: string | null): void | Promise<unknown>;
  /** The highlighted family while the list is open; null when it closes or rests on the default. */
  onPreview(name: string | null, owner?: object): void;
  /** The CSS stack a family's row and the button draw in; a fixed-pitch fallback unless given
   * (the App Font passes uiFontFace, a system one). */
  face?: (name: string) => string;
}) {
  const [open, setOpen] = useState(false);
  const [query, setQuery] = useState("");
  const [anchor, setAnchor] = useState<HTMLElement | null>(null);
  const showing = useRef<string | null>(null);
  const owner = useRef<object | null>(null);
  const dwellCleanup = useRef<(() => void) | null>(null);
  const cancelDwell = () => {
    if (dwellCleanup.current !== null) {
      dwellCleanup.current();
      dwellCleanup.current = null;
    }
  };
  const preview = (name: string | null) => {
    cancelDwell();
    if (name === showing.current) return;
    // No preview left to show: end the one in effect under its own owner.
    if (name === null) return end();
    showing.current = name;
    owner.current = {};
    onPreview(name, owner.current);
  };
  // A save that settles late passes the owner it started under: a newer preview (and the pointer's
  // pending dwell in a reopened list) belongs to someone else and is left alone.
  const end = (expectedOwner?: object) => {
    if (expectedOwner !== undefined && owner.current !== expectedOwner) return;
    if (expectedOwner === undefined) cancelDwell();
    if (showing.current !== null) {
      const currentOwner = owner.current;
      showing.current = null;
      owner.current = null;
      onPreview(null, currentOwner ?? undefined);
    }
  };
  const onUnmount = useEffectEvent(() => end());
  useEffect(() => () => onUnmount(), []);
  const highlight = (name: string | undefined, by: "keyboard" | "pointer" | "none") => {
    const target = name && name !== DEFAULT_FONT_ROW ? name : null;
    if (by === "keyboard") return preview(target);
    cancelDwell();
    if (target === showing.current) return;
    const doc = anchor?.ownerDocument;
    const start = Date.now();
    const dueAt = start + DWELL_MS;
    let timer: ReturnType<typeof setTimeout> | undefined;
    let done = false;
    let unsubscribe = () => {};
    const clear = () => {
      if (timer !== undefined) {
        clearTimeout(timer);
        timer = undefined;
      }
    };
    const cleanup = () => {
      done = true;
      clear();
      unsubscribe();
    };
    const finish = () => {
      if (done) return;
      done = true;
      clear();
      unsubscribe();
      if (dwellCleanup.current === cleanup) dwellCleanup.current = null;
      preview(target);
    };
    const arm = (now: number) => {
      if (done || timer !== undefined) return;
      const left = dueAt - now;
      if (left <= 0) {
        finish();
        return;
      }
      // timeout: font picker hover preview dwell; hibernates while hidden.
      timer = setTimeout(() => {
        timer = undefined;
        if (done) return;
        const nowAt = Date.now();
        if (dueAt - nowAt > 0) {
          arm(nowAt);
          return;
        }
        finish();
      }, left);
    };
    dwellCleanup.current = cleanup;
    unsubscribe = onPageVisibilityChange((hidden) => {
      if (done) return;
      if (hidden) clear();
      else arm(Date.now());
    }, doc);
    if (!isPageHidden(doc)) arm(start);
  };
  const dismiss = () => {
    setOpen(false);
    setQuery("");
  };
  const close = () => {
    cancelDwell();
    dismiss();
    end();
  };
  useEffect(() => {
    if (disabled && open) close();
  });
  // Write first, then end the preview: the app goes from the preview to the same saved font.
  const pick = (name: string) => {
    cancelDwell();
    dismiss();
    const chosen = name === DEFAULT_FONT_ROW ? null : names.includes(name) ? name : undefined;
    if (chosen === undefined || chosen === value) return end();
    const pickOwner = owner.current;
    void Promise.resolve(onPick(chosen)).finally(() => {
      if (pickOwner) end(pickOwner);
    });
  };
  const popupOpen = open && !disabled;
  // Build the filtered system font rows only while the popover is open.
  const { rows, recent: recentRows } = popupOpen
    ? fontRows({ names, recent, query })
    : { rows: [], recent: EMPTY_RECENT };
  const triggerProps = usePopoverTrigger(open && !disabled, (next) => {
    if (disabled) return;
    if (next) setOpen(true);
    else close();
  });
  return (
    <span className="domain">
      <Button
        ref={setAnchor}
        type="button"
        className="button domain-button"
        data-font-picker=""
        data-popup-open={open && !disabled ? "" : undefined}
        aria-labelledby={labelId}
        disabled={disabled}
        style={value ? { fontFamily: face(value) } : undefined}
        {...triggerProps}
      >
        {value ?? defaultLabel}
        <Icon name="chevron.popup" className="popup-caret" />
      </Button>
      <Popover
        id={triggerProps["aria-controls"]}
        open={open && !disabled}
        onOpenChange={(next) => (next ? setOpen(true) : close())}
        anchor={anchor}
        label={title}
        className="domain-panel font-picker-panel"
      >
        <Combobox
          inline
          suggestions={rows}
          onQuery={setQuery}
          onSubmit={pick}
          onCancel={close}
          onHighlight={highlight}
          isItemCurrent={(name) => (name === DEFAULT_FONT_ROW ? value === null : name === value)}
          label={title}
          placeholder={t("settingsPage.filter")}
          inputClassName="field font-search"
          listClassName="domain-list"
          itemClassName="domain-option"
          renderItem={(name) =>
            name === DEFAULT_FONT_ROW ? (
              <span className="font-option-row">
                <span className="font-option-name">{defaultLabel}</span>
                {value === null && <Icon name="check" className="font-option-check" />}
              </span>
            ) : (
              <span className="font-option-row" data-font-option={name}>
                <span className="font-option-name" style={{ fontFamily: face(name) }}>
                  {name}
                </span>
                {recentRows.has(name) && <span className="font-option-tag">{t("settingsPage.font.recent")}</span>}
                {name === value && <Icon name="check" className="font-option-check" />}
              </span>
            )
          }
        />
        {rows.length === 0 && <output className="empty block">{t("settingsPage.font.noMatch")}</output>}
      </Popover>
    </span>
  );
}
