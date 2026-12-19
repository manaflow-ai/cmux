// Phase 1 custom setting editors (Appearance > Interface theme, Transparency, Open theme file).
// Kept separate from components/Phase1Rows.tsx so Editor.tsx -> Phase1Editors.tsx has zero cycle
// with SettingRow.tsx -> Editor.tsx.
import { useState } from "react";
import { Button } from "../../../ui/Button";
import { Select as UiSelect, type SelectOption } from "../../../ui/Select";
import { useStore } from "../context";
import type { EditorProps } from "./types";
import iconDebug from "../assets/app-icon-debug.png";
import iconNightly from "../assets/app-icon-nightly.png";
import iconRC from "../assets/app-icon-rc.png";
import iconStableDark from "../assets/app-icon-stable-dark.png";
import iconStableLight from "../assets/app-icon-stable.png";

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

type AppIconChoice = {
  value: "automatic" | "light" | "dark" | "stable" | "debug" | "nightly" | "rc";
  label: string;
  image?: string;
  automatic?: boolean;
};

const APP_ICON_CHOICES: readonly AppIconChoice[] = [
  { value: "automatic", label: "Automatic", automatic: true },
  { value: "light", label: "Light", image: iconStableLight },
  { value: "dark", label: "Dark", image: iconStableDark },
  { value: "stable", label: "Stable", image: iconStableLight },
  { value: "debug", label: "Dev", image: iconDebug },
  { value: "nightly", label: "Nightly", image: iconNightly },
  { value: "rc", label: "RC", image: iconRC },
];

function AppIconChoiceLabel({ choice }: { choice: AppIconChoice }) {
  return (
    <span className="app-icon-opt">
      {choice.automatic ? (
        <span className="app-icon-opt-pair" aria-hidden="true">
          <img src={iconStableLight} alt="" />
          <img src={iconStableDark} alt="" />
        </span>
      ) : (
        <img className="app-icon-opt-image" src={choice.image} alt="" />
      )}
      <span>{choice.label}</span>
    </span>
  );
}

/** App icon picker with the actual light, dark, and channel artwork in its menu. */
export function AppIconEditor({ row, value, disabled, labelId }: EditorProps) {
  const store = useStore();
  const current = typeof value === "string" && value ? value : String(row.default ?? "automatic");
  const options: SelectOption[] = APP_ICON_CHOICES.map((choice) => ({
    value: choice.value,
    label: <AppIconChoiceLabel choice={choice} />,
  }));
  const onChange = (next: string) => {
    void (next === "" ? store.reset(row.key) : store.set(row.key, next));
  };

  return (
    <span className="select" data-app-icon-select="">
      <select
        className="field ui-select-native"
        value={current}
        disabled={disabled}
        aria-labelledby={labelId}
        aria-hidden="true"
        tabIndex={-1}
        onChange={(event) => onChange(event.currentTarget.value)}
      >
        {APP_ICON_CHOICES.map((choice) => (
          <option key={choice.value} value={choice.value}>
            {choice.label}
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
