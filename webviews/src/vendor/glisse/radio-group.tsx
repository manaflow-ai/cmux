// Glisse by Kelvin Zhang (0kzh), https://github.com/0kzh/glisse at 91ea5e93786588b57c952ba28add1a4192caecc0.
// MIT License, Copyright (c) 2026 Kelvin Zhang: see LICENSE in this folder. Vendored source; see README.md.

import {
  forwardRef,
  useId,
  type ForwardRefExoticComponent,
  type HTMLAttributes,
  type ReactNode,
  type RefAttributes,
} from "react";

import { useControllable } from "./internal/controllable";
import { cx } from "./internal/cx";

export interface RadioGroupItem {
  value: string;
  label: ReactNode;
  disabled?: boolean;
}

export interface RadioGroupProps extends Omit<HTMLAttributes<HTMLDivElement>, "defaultValue" | "onChange"> {
  items: RadioGroupItem[];
  /** The chosen item's `value`, or `null` for none. */
  value?: string | null;
  defaultValue?: string | null;
  onValueChange?: (value: string) => void;
  /** The name its value is submitted under in a form. */
  name?: string;
  disabled?: boolean;
  /** Whether its items run down the page or across it. */
  orientation?: "vertical" | "horizontal";
}

/** A choice of one from a few, as macOS radio buttons. They're the browser's own, so the arrows move the choice and a form submits it. */
export const RadioGroup: ForwardRefExoticComponent<RadioGroupProps & RefAttributes<HTMLDivElement>> = /* @__PURE__ */ forwardRef<
  HTMLDivElement,
  RadioGroupProps
>(function RadioGroup(
  { items, value: controlled, defaultValue = null, onValueChange, name, disabled, orientation = "vertical", className, ...props },
  ref,
) {
  const own = useId();
  const [value, setValue] = useControllable<string | null, string>(controlled, defaultValue, onValueChange);

  return (
    <div ref={ref} role="radiogroup" aria-orientation={orientation} className={cx("lg-radio-group", className)} data-orientation={orientation} {...props}>
      {items.map((item) => (
        <label key={item.value} className="lg-radio" data-disabled={disabled || item.disabled ? "" : undefined}>
          <input
            type="radio"
            name={name ?? own}
            value={item.value}
            checked={item.value === value}
            disabled={disabled || item.disabled}
            onChange={() => setValue(item.value)}
          />
          <span>{item.label}</span>
        </label>
      ))}
    </div>
  );
});
