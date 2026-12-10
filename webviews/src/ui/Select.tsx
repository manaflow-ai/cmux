import { useId, type ReactNode } from "react";
import { Menu, MenuButton, MenuPopup, MenuRadioGroup, MenuRadioItem } from "./Menu";
import { cx } from "./cx";
import type { NativePopupDescription } from "./nativePopup";
import type { NativePopupEvent, NativePopupRow } from "./popupProtocol";
import { popupAction } from "./popupDescriptors";

function selectionRows(rows: readonly NativePopupRow[], keepOpen: boolean): NativePopupRow[] {
  return rows.map((row) => ({
    ...row,
    ...(row.kind === "action" ? { keepOpen } : {}),
    ...(row.children ? { children: selectionRows(row.children, keepOpen) } : {}),
    ...(row.actions ? { actions: row.actions.map((action) => ({ ...action, keepOpen })) } : {}),
  }));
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
  native?: {
    model: NativePopupDescription;
    onDismiss?(): void;
    /** Every event of the native popup after the select's own handling (a search field's text). */
    onEvent?(event: NativePopupEvent): void;
  };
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
  const selected = options.find((option) => option.value === value);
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
          native
            ? {
                model: {
                  ...native.model,
                  rows: selectionRows(native.model.rows, closeOnPick !== true),
                  ...(native.model.rail ? { rail: selectionRows(native.model.rail, closeOnPick !== true) } : {}),
                  ...(native.model.footer ? { footer: selectionRows(native.model.footer, closeOnPick !== true) } : {}),
                },
                onEvent: (event: NativePopupEvent) => {
                  const action = event.type === "pick" ? popupAction(native.model, event.id) : undefined;
                  // Only option rows carry a domain value. Auxiliary identities and
                  // unrelated control changes cannot select an option with the same text.
                  const picked = action?.value;
                  if (picked !== undefined && options.some((option) => option.value === picked && !option.disabled))
                    onChange(picked);
                  native.onEvent?.(event);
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
          {...(align ? { align } : {})}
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
