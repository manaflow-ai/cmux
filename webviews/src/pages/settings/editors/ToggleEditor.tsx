import { useStore } from "../context";
import type { EditorProps } from "./types";
import { GlisseSwitch } from "../glisseControls";

/** The page's one switch control, Glisse's (a schema toggle, or a page choice such as Match System Appearance). */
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
  // Glisse's Liquid Glass switch (glisseControls.tsx): the knob and the on color run on one spring
  // each, side by side, so the knob never slides while the track's color waits (#74176). A tap
  // toggles; a drag lands where it is let go.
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
