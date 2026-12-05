// Glisse by Kelvin Zhang (0kzh), https://github.com/0kzh/glisse at 91ea5e93786588b57c952ba28add1a4192caecc0.
// MIT License, Copyright (c) 2026 Kelvin Zhang: see LICENSE in this folder. Vendored source; see README.md.

import {
  forwardRef,
  useEffect,
  useImperativeHandle,
  useRef,
  type CSSProperties,
  type ForwardRefExoticComponent,
  type RefAttributes,
  type SelectHTMLAttributes,
} from "react";

import { useControllable } from "./internal/controllable";
import { cx } from "./internal/cx";
import { useRefraction } from "./internal/refraction";

export interface SelectItem {
  value: string;
  label: string;
  disabled?: boolean;
}

export interface SelectProps extends Omit<SelectHTMLAttributes<HTMLSelectElement>, "value" | "defaultValue" | "onChange" | "multiple" | "size"> {
  items: SelectItem[];
  value?: string;
  defaultValue?: string;
  onValueChange?: (value: string) => void;
  style?: CSSProperties;
  /** Its height: `sm` 28, `md` 32 or `lg` 40 px. With none, its own, or the `size` of the Modal it's in. */
  size?: "sm" | "md" | "lg";
}

/**
 * A button of glass that shows one choice and pops up the rest, as a macOS
 * pop-up button. The list is the browser's own, so it's the system's on a
 * phone, and it labels and submits as a select.
 */
export const Select: ForwardRefExoticComponent<SelectProps & RefAttributes<HTMLSelectElement>> = /* @__PURE__ */ forwardRef<
  HTMLSelectElement,
  SelectProps
>(function Select({ items, value: controlled, defaultValue, onValueChange, size, className, style, ...props }, forwardedRef) {
  const rootRef = useRef<HTMLSpanElement>(null);
  const selectRef = useRef<HTMLSelectElement>(null);
  useImperativeHandle(forwardedRef, () => selectRef.current!);
  useRefraction(rootRef);
  const initial = defaultValue ?? items[0]?.value ?? "";
  const [value, setValue] = useControllable(controlled, initial, onValueChange);

  // A form's reset puts the browser's select back to its first option without
  // a word: it's put back to what it started as, and says so.
  const latest = useRef({ value, initial, setValue });
  latest.current = { value, initial, setValue };
  useEffect(() => {
    const select = selectRef.current!;
    const form = select.form;
    if (!form) return;
    const reset = () =>
      // Once the form has reset it.
      setTimeout(() => {
        const { value, initial, setValue } = latest.current;
        if (value !== initial) setValue(initial);
        select.value = initial;
      });
    form.addEventListener("reset", reset);
    return () => form.removeEventListener("reset", reset);
  }, []);

  return (
    <span ref={rootRef} className={cx("lg-glass lg-select", className)} style={style} data-disabled={props.disabled ? "" : undefined} data-size={size}>
      <select ref={selectRef} value={value} onChange={(event) => setValue(event.target.value)} {...props}>
        {items.map((item) => (
          <option key={item.value} value={item.value} disabled={item.disabled}>
            {item.label}
          </option>
        ))}
      </select>
      <svg viewBox="0 0 16 16" aria-hidden="true">
        <path d="m5 6.5 3-3 3 3M5 9.5l3 3 3-3" />
      </svg>
    </span>
  );
});
