// Phase 1 custom setting editors (Appearance > Interface theme, Transparency, Open theme file).
// Kept separate from components/Phase1Rows.tsx so Editor.tsx -> Phase1Editors.tsx has zero cycle
// with SettingRow.tsx -> Editor.tsx.
import { useState } from "react";
import { Button } from "../../../ui/Button";
import { Select as UiSelect, type SelectOption } from "../../../ui/Select";
import { useStore } from "../context";
import { menuChoices, pickMenuChoice } from "./menuChoices";
import type { EditorProps } from "./types";
import iconClear from "../assets/app-icon-clear.png";
import iconClearDark from "../assets/app-icon-clear-dark.png";
import iconDark from "../assets/app-icon-dark.png";
import iconDebug from "../assets/app-icon-debug.png";
import iconLight from "../assets/app-icon-light.png";
import iconMono from "../assets/app-icon-mono.png";
import iconNightly from "../assets/app-icon-nightly.png";
import iconRC from "../assets/app-icon-rc.png";
import iconStable from "../assets/app-icon-stable.png";
import iconTinted from "../assets/app-icon-tinted.png";
import iconTintedDark from "../assets/app-icon-tinted-dark.png";

/** Visual Solid vs Liquid Glass thumbnail picker for `appearance.liquidGlass` (Lab parity). */
export function TransparencyThumbsEditor({ row, value, disabled, labelId }: EditorProps) {
  const store = useStore();
  const isGlass = value !== false;

  return (
    // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role
    <div className="thumb-group" role="group" aria-labelledby={labelId} data-transparency-picker="">
      <Button
        bare
        type="button"
        className="thumb-opt"
        aria-pressed={!isGlass}
        data-glass-option="solid"
        disabled={disabled}
        onClick={() => void store.set(row.key, false)}
      >
        <span className="thumb-box thumb-box-solid" aria-hidden="true">
          <span className="thumb-bar thumb-bar-solid" />
        </span>
        <span>Solid</span>
      </Button>
      <Button
        bare
        type="button"
        className="thumb-opt"
        aria-pressed={isGlass}
        data-glass-option="glass"
        disabled={disabled}
        onClick={() => void store.set(row.key, true)}
      >
        <span className="thumb-box thumb-box-glass" aria-hidden="true">
          <span className="thumb-bar thumb-bar-glass" />
        </span>
        <span>Liquid Glass</span>
      </Button>
    </div>
  );
}

/** Action button for `appearance.themeFile`: opens the Ghostty config file in cmux's editor. */
export function ThemeFileButtonEditor({ disabled, labelId }: EditorProps) {
  const store = useStore();
  const [busy, setBusy] = useState(false);

  const openFile = () => {
    setBusy(true);
    return store.runAction("palette.openGhosttySettings").finally(() => setBusy(false));
  };

  return (
    <Button
      type="button"
      variant="subtle"
      className="button"
      aria-labelledby={labelId}
      data-theme-file-open=""
      disabled={disabled || busy}
      onClick={() => void openFile()}
    >
      Open Ghostty config
    </Button>
  );
}

const MODE_META: readonly { value: "system" | "light" | "dark"; label: string; swatchClass: string }[] = [
  { value: "system", label: "System preference", swatchClass: "swatch-mini-sys" },
  { value: "light", label: "Light", swatchClass: "swatch-mini-light" },
  { value: "dark", label: "Dark", swatchClass: "swatch-mini-dark" },
];

/** Interface theme (`appearance.mode`) dropdown with crisp mini Aa appearance swatches. */
export function InterfaceThemeEditor({ row, value, disabled, labelId }: EditorProps) {
  const store = useStore();
  const current = typeof value === "string" && value ? value : String(row.default ?? "system");
  const options: SelectOption[] = MODE_META.map((item) => ({
    value: item.value,
    label: (
      <span className="mode-opt">
        <span className={`swatch-mini ${item.swatchClass}`} aria-hidden="true">
          {item.value === "system" ? (
            <>
              <span className="swatch-mini-dark-glyph">A</span>
              <span className="swatch-mini-light-glyph">a</span>
            </>
          ) : (
            "Aa"
          )}
        </span>
        <span>{item.label}</span>
      </span>
    ),
  }));

  const onChange = (next: string) => {
    void (next === "" ? store.reset(row.key) : store.set(row.key, next));
  };

  return (
    <span className="select" data-mode-select="">
      <select
        className="field ui-select-native"
        value={current}
        disabled={disabled}
        aria-labelledby={labelId}
        aria-hidden="true"
        // ui-allow: automation mirror, not a Tab stop (the Menu-backed Select beside it is).
        tabIndex={-1}
        onChange={(event) => onChange(event.currentTarget.value)}
      >
        {MODE_META.map((item) => (
          <option key={item.value} value={item.value}>
            {item.label}
          </option>
        ))}
      </select>
      <UiSelect
        value={current}
        options={options}
        disabled={disabled}
        label=""
        labelledBy={labelId}
        onChange={onChange}
        closeOnPick
        itemAligned
        className="ui-select-shared"
        buttonClassName="field"
      />
    </span>
  );
}

const iconArtwork: Record<string, string> = {
  automatic: iconLight,
  light: iconLight,
  dark: iconDark,
  mono: iconMono,
  tinted: iconTinted,
  tintedDark: iconTintedDark,
  clear: iconClear,
  clearDark: iconClearDark,
  stable: iconStable,
  debug: iconDebug,
  nightly: iconNightly,
  rc: iconRC,
};

/** Like the iPhone picker, show every icon and split Automatic diagonally between its two looks. */
export function AppIconEditor({ row, value, disabled, labelId }: EditorProps) {
  const store = useStore();
  const { selected, options } = menuChoices(row, value ?? row.default);
  return (
    <div role="radiogroup" aria-labelledby={labelId} data-app-icon-picker="">
      {options.map((option) => (
        <label key={option.value} className="thumb-opt" data-on={selected === option.value ? "" : undefined}>
          <input
            className="crafted-sr-radio"
            type="radio"
            name={labelId}
            aria-label={option.label}
            value={option.value}
            checked={selected === option.value}
            disabled={disabled}
            onChange={() => pickMenuChoice(store, row, option.value)}
          />
          <span className="app-icon-preview" aria-hidden="true">
            <img src={iconArtwork[option.value]} alt="" draggable={false} />
            {option.value === "automatic" && <img src={iconDark} alt="" draggable={false} />}
          </span>
          <span>{option.label}</span>
        </label>
      ))}
    </div>
  );
}
