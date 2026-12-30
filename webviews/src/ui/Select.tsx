import { useId, useMemo, type ReactNode } from "react";
import { Menu, MenuButton, MenuPopup, MenuRadioGroup, MenuRadioItem } from "./Menu";
import { cx } from "./cx";
import type { NativePopupDescription } from "./nativePopup";
import type { NativePopupEvent, NativePopupRow } from "./popupProtocol";
import { popupAction } from "./popupDescriptors";

function findOptionByValue(options: readonly SelectOption[], value: string): SelectOption | undefined {
  for (let i = 0; i < options.length; i += 1) {
    const option = options[i]!;
    if (option.value === value) return option;
  }
  return undefined;
}

function hasEnabledOption(options: readonly SelectOption[], value: string): boolean {
  for (let i = 0; i < options.length; i += 1) {
    const option = options[i]!;
    if (option.value === value && !option.disabled) return true;
  }
  return false;
}

function cloneRowActions(
  actions: NonNullable<NativePopupRow["actions"]>,
  keepOpen: boolean,
): NonNullable<NativePopupRow["actions"]> {
  const out: NonNullable<NativePopupRow["actions"]> = [];
  for (let i = 0; i < actions.length; i += 1) {
    out.push({ ...actions[i]!, keepOpen });
  }
  return out;
}

function selectionRows(rows: readonly NativePopupRow[], keepOpen: boolean): NativePopupRow[] {
  const out: NativePopupRow[] = [];
  for (let i = 0; i < rows.length; i += 1) {
    const row = rows[i]!;
    const next: NativePopupRow = { ...row };
    if (row.kind === "action") next.keepOpen = keepOpen;
    if (row.children) next.children = selectionRows(row.children, keepOpen);
    if (row.actions) next.actions = cloneRowActions(row.actions, keepOpen);
    out.push(next);
  }
  return out;
}

function buildNativeModel(model: NativePopupDescription, keepOpen: boolean): NativePopupDescription {
  const next: NativePopupDescription = {
    ...model,
    rows: selectionRows(model.rows, keepOpen),
  };
  if (model.rail) next.rail = selectionRows(model.rail, keepOpen);
  if (model.footer) next.footer = selectionRows(model.footer, keepOpen);
  return next;
}

/** One option in a shared macOS-style select. */
export interface SelectOption {
  value: string;
  label: ReactNode;
  disabled?: boolean;
  shortcut?: string;
}

/** Props for a select backed by the shared Menu primitive. */
export interface SelectProps {
  value: string;
  options: readonly SelectOption[];
  onChange(value: string): void;
  label: string;
  labelledBy?: string;
  disabled?: boolean;
  placeholder?: ReactNode;
  className?: string;
  buttonClassName?: string;
  popupClassName?: string;
  /** Close the menu when an option is picked (the shared Menu keeps a radio menu open by default). */
  closeOnPick?: boolean;
  /** The trigger edge the menu lines up with: `end` for a trigger whose right edge stays put as its
   * value changes width (a right-aligned value), so a closing menu never slides. */
  align?: "start" | "end";
  /** Anchor the checked option directly over the trigger (Linear / macOS pop-up button style). */
  itemAligned?: boolean;
  /** Declarative native rows. Supplying this routes the open select to WebPopupHost. */
  native?: { model: NativePopupDescription; onDismiss?(): void };
}

/** A single-choice menu with native keyboard, VoiceOver and press-drag-release behavior. */
export function Select({
  value,
  options,
  onChange,
  label,
  labelledBy,
  disabled = false,
  placeholder = "",
  className,
  buttonClassName,
  popupClassName,
  closeOnPick,
  align,
  itemAligned,
  native,
}: SelectProps) {
  const selected = findOptionByValue(options, value);
  const nativeSourceModel = native?.model;
  const keepOpen = closeOnPick !== true;
  const nativeModel = useMemo(
    () => (nativeSourceModel ? buildNativeModel(nativeSourceModel, keepOpen) : undefined),
    [nativeSourceModel, keepOpen],
  );
  // The trigger's name is the field's label followed by its current value ("Color scheme, Dark"),
  // the way a native pop-up button and Base UI Select announce it. An `aria-label` alone would
  // replace the button's content, so VoiceOver would hear the label without the value.
  const id = useId();
  const labelId = `${id}-label`;
  const valueId = `${id}-value`;
  return (
    <span className={cx("ui-select", className)}>
      {labelledBy ? null : (
        <span id={labelId} hidden>
          {label}
        </span>
      )}
      <Menu
        native={
          native && nativeModel
            ? {
                model: nativeModel,
                onEvent: (event: NativePopupEvent) => {
                  const action = event.type === "pick" ? popupAction(native.model, event.id) : undefined;
                  // Only option rows carry a domain value. Auxiliary identities and
                  // unrelated control changes cannot select an option with the same text.
                  const picked = action?.value;
                  if (picked !== undefined && hasEnabledOption(options, picked)) onChange(picked);
                },
                onDismiss: native.onDismiss,
              }
            : undefined
        }
      >
        <MenuButton
          className={cx("ui-select-button", buttonClassName)}
          label={label}
          aria-labelledby={`${labelledBy ?? labelId} ${valueId}`}
          disabled={disabled}
          aria-haspopup="menu"
          fieldTrigger
        >
          <span id={valueId} className="ui-select-value">
            {selected?.label ?? placeholder}
          </span>
          <span className="ui-select-chevron" aria-hidden="true" />
        </MenuButton>
        <MenuPopup
          className={cx("ui-select-popup", popupClassName)}
          matchTrigger
          itemAligned={itemAligned}
          align={align}
        >
          <MenuRadioGroup value={value} onValueChange={onChange}>
            {options.map((option) => (
              <MenuRadioItem
                key={option.value}
                value={option.value}
                disabled={option.disabled}
                shortcut={option.shortcut}
                closeOnClick={closeOnPick}
                className="ui-select-option"
              >
                {option.label}
              </MenuRadioItem>
            ))}
          </MenuRadioGroup>
        </MenuPopup>
      </Menu>
    </span>
  );
}
