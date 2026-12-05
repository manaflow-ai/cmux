import { Button } from "../../../ui/Button";
import { useSettingsSelector, useStore } from "../context";
import { soundTitle } from "../format";
import { Icon } from "../icons";
import { valueOf } from "../store";
import { t, text } from "../strings";
import { Select } from "./Select";
import type { EditorProps } from "./types";

/** The menu item that asks for a sound file of the person's own; never a stored value. */
export const CUSTOM_SOUND = "__cmux_custom_sound__";

export function SoundEditor({ row, value, disabled, labelId }: EditorProps) {
  const store = useStore();
  const sounds = useSettingsSelector((state) => state.domains.sounds);
  const parentSound = useSettingsSelector((state) => {
    const fallback = valueOf(state, "notifications.sound");
    return typeof fallback === "string" && fallback ? fallback : "default";
  });
  const hasUnsetDefault = row.default === null && row.default_label !== null;
  const current = typeof value === "string" ? value : hasUnsetDefault ? "" : String(row.default ?? "default");
  const names = current === "" || sounds.includes(current) ? sounds : [current, ...sounds];
  const playable = current === "" ? parentSound : current;
  return (
    <span className="sound-editor">
      <Select
        value={current}
        disabled={disabled}
        labelId={labelId}
        onChange={(next) => {
          if (next === CUSTOM_SOUND) void store.importSound(row.key);
          else if (next === "" && hasUnsetDefault) void store.reset(row.key);
          else void store.set(row.key, next);
        }}
      >
        {hasUnsetDefault && <option value="">{text(row.default_label)}</option>}
        {names.map((name) => (
          <option key={name} value={name}>
            {soundTitle(name)}
          </option>
        ))}
        <option value={CUSTOM_SOUND}>{t("settingsPage.customSound")}</option>
      </Select>
      <Button
        type="button"
        icon
        size="sm"
        variant="ghost"
        className="icon-button"
        aria-label={t("settingsPage.playSound")}
        disabled={disabled || playable === "none"}
        onClick={() => store.playSound(playable)}
      >
        <Icon name="play" />
      </Button>
    </span>
  );
}
