// A search result's editor before the person reaches for it: the switch or menu button as it looks,
// with none of its machinery (Base UI's switch and menu, their hooks and listeners). A one-letter
// search draws a screen of rows at once, and those editors were a third of the key's work (VM
// ablation, 2026-12-03). The row draws its real editor once the pointer enters it or it takes the
// focus (SettingRow `lazyEditor`), so every press, drag and key reaches the real control; a face
// that is activated anyway (VoiceOver, a script) does what the control does.
import { useCallback, useLayoutEffect, useRef, useState, type FocusEvent, type RefObject } from "react";
import { useStore } from "../context";
import type { SchemaRow } from "../schema";
import { menuChoices, pickMenuChoice } from "./MenuEditor";

/**
 * The page's switch (ToggleEditor, Glisse's Switch) as it draws at rest: its button, track, fill
 * and knob, with none of its springs, lens or listeners. glisse's sheet places the knob and shows
 * the fill from `aria-checked` alone, so the face and the live switch draw the same pixels.
 */
export function SwitchFace({
  row,
  checked,
  disabled,
  labelId,
}: {
  row: SchemaRow;
  checked: boolean;
  disabled: boolean;
  labelId: string;
}) {
  const store = useStore();
  return (
    <button
      type="button"
      role="switch"
      className="lg-switch glisse-switch"
      data-face=""
      aria-checked={checked}
      aria-labelledby={labelId}
      disabled={disabled}
      onClick={() => void store.set(row.key, !checked)}
    >
      <span className="lg-switch-bed" aria-hidden="true">
        <span className="lg-switch-track">
          <span className="lg-switch-fill" />
        </span>
      </span>
      <span className="lg-switch-thumb" aria-hidden="true">
        <span className="lg-thumb-face" />
      </span>
    </button>
  );
}

/**
 * A menu row's control (MenuEditor, editors/Select.tsx) as it draws: the native mirror and the menu
 * button with the shown value. Activated, it asks the row for its real menu (`onOpen`).
 */
export function MenuFace({
  row,
  value,
  disabled,
  labelId,
  onOpen,
}: {
  row: SchemaRow;
  value: unknown;
  disabled: boolean;
  labelId: string;
  onOpen(): void;
}) {
  const store = useStore();
  const { selected, options } = menuChoices(row, value);
  const valueId = `${labelId}-value`;
  return (
    <span className="select glisse-select" data-face="">
      <select
        className="field ui-select-native"
        value={selected}
        disabled={disabled}
        aria-labelledby={labelId}
        aria-hidden="true"
        // ui-allow: an automation mirror, not a control (editors/Select.tsx).
        tabIndex={-1}
        onChange={(event) => pickMenuChoice(store, row, event.currentTarget.value)}
      >
        {options.map((option) => (
          <option key={option.value} value={option.value}>
            {option.label}
          </option>
        ))}
      </select>
      <span className="ui-select ui-select-shared">
        <button
          type="button"
          className="ui-button ui-select-button field"
          aria-labelledby={`${labelId} ${valueId}`}
          aria-haspopup="menu"
          aria-expanded={false}
          data-field-trigger=""
          disabled={disabled}
          data-disabled={disabled ? "" : undefined}
          onClick={onOpen}
        >
          <span id={valueId} className="ui-select-value">
            {options.find((option) => option.value === selected)?.label ?? ""}
          </span>
          <span className="ui-select-chevron" aria-hidden="true" />
        </button>
      </span>
    </span>
  );
}

/** The row's events that draw its real editor in place of the face. */
export interface WakeHandlers {
  onPointerEnter: () => void;
  onPointerDown: () => void;
  onPointerUp: () => void;
  onFocus: (event: FocusEvent<HTMLElement>) => void;
}

/**
 * A lazy editor's wake (SettingRow): `live` is whether the real editor draws. The pointer entering
 * the row wakes it, as does the focus coming in from the keyboard, and then the real control takes
 * the focus the face had. A press does not wake the row: the face would leave between the press and
 * the release, so the click would miss it; the face does what the control does. `open()` wakes the
 * row and opens the real menu (a menu face activated).
 */
export function useFaceWake(lazy: boolean, frame: RefObject<HTMLElement | null>) {
  const [live, setLive] = useState(!lazy);
  const [handOff, setHandOff] = useState<"focus" | "open" | null>(null);
  const pressed = useRef(false);
  useLayoutEffect(() => {
    if (!handOff || !live) return;
    setHandOff(null);
    const control = frame.current?.querySelector<HTMLElement>('.ui-select-button, [role="switch"]');
    control?.focus();
    if (handOff === "open") control?.click();
  }, [handOff, live, frame]);
  const wake = useCallback(() => setLive(true), []);
  const on: WakeHandlers = {
    onPointerEnter: wake,
    onPointerDown: () => {
      pressed.current = true;
      // The press ends wherever the pointer is let go (or the press is taken away), in the row or not.
      const release = () => {
        pressed.current = false;
        window.removeEventListener("pointerup", release, true);
        window.removeEventListener("pointercancel", release, true);
      };
      window.addEventListener("pointerup", release, true);
      window.addEventListener("pointercancel", release, true);
    },
    onPointerUp: () => void (pressed.current = false),
    onFocus: (event) => {
      if (pressed.current) return;
      if (event.target instanceof Element && event.target.closest("[data-face]")) setHandOff("focus");
      setLive(true);
    },
  };
  const open = () => {
    setHandOff("open");
    setLive(true);
  };
  return { live, on, open };
}
