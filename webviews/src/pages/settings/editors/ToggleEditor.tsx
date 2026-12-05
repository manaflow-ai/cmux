import { Switch as SharedSwitch } from "../../../ui/Switch";
import { useStore } from "../context";
import type { EditorProps } from "./types";
import { GlisseSwitch, useGlisseControls } from "../glisseControls";

/** The page's one switch control (a schema toggle, or a page choice such as Match System Appearance). */
export function Switch({
  checked,
  disabled,
  labelId,
  onToggle,
}: {
  checked: boolean;
  disabled: boolean;
  labelId: string;
  onToggle(next: boolean): void;
}) {
  const glisse = useGlisseControls();
  if (glisse) {
    return (
      <GlisseSwitch
        className="glisse-switch"
        checked={checked}
        disabled={disabled}
        aria-labelledby={labelId}
        onCheckedChange={onToggle}
      />
    );
  }
  return (
    <SharedSwitch
      nativeButton
      render={<button type="button" aria-labelledby={labelId} />}
      size="sm"
      checked={checked}
      aria-labelledby={labelId}
      disabled={disabled}
      onCheckedChange={onToggle}
    />
  );
}

export function ToggleEditor({ row, value, disabled, labelId }: EditorProps) {
  const store = useStore();
  return (
    <Switch
      checked={value === true}
      disabled={disabled}
      labelId={labelId}
      onToggle={(next) => void store.set(row.key, next)}
    />
  );
}
