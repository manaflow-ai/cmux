// Phase 1 custom setting editors (Appearance > Interface theme, Transparency, Open theme file).
// Kept separate from components/Phase1Rows.tsx so Editor.tsx -> Phase1Editors.tsx has zero cycle
// with SettingRow.tsx -> Editor.tsx.
import { useState } from "react";
import { Button } from "../../../ui/Button";
import { Select as UiSelect, type SelectOption } from "../../../ui/Select";
import { useStore } from "../context";
import { t } from "../strings";
import type { EditorProps } from "./types";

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
        <span>{t("settingsPage.presets.solid")}</span>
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

  const openFile = async () => {
    setBusy(true);
    try {
      await store.runAction("palette.openGhosttySettings");
    } finally {
      setBusy(false);
    }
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
      {t("settingsPage.theme.openGhosttyConfig")}
    </Button>
  );
}

/** `labelKey`: the mode's catalog key, read at render so a language change redraws it. */
const MODE_META: readonly { value: "system" | "light" | "dark"; labelKey: string; swatchClass: string }[] = [
  { value: "system", labelKey: "settingsPage.theme.systemPreference", swatchClass: "swatch-mini-sys" },
  { value: "light", labelKey: "settings.choice.appearanceMode.light", swatchClass: "swatch-mini-light" },
  { value: "dark", labelKey: "settings.choice.appearanceMode.dark", swatchClass: "swatch-mini-dark" },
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
        <span>{t(item.labelKey)}</span>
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
            {t(item.labelKey)}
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
