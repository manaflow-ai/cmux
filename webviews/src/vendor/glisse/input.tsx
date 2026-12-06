// Glisse by Kelvin Zhang (0kzh), https://github.com/0kzh/glisse at 91ea5e93786588b57c952ba28add1a4192caecc0.
// MIT License, Copyright (c) 2026 Kelvin Zhang: see LICENSE in this folder. Vendored source; see README.md.

import {
  forwardRef,
  useImperativeHandle,
  useRef,
  type ForwardRefExoticComponent,
  type InputHTMLAttributes,
  type ReactNode,
  type RefAttributes,
} from "react";

import { useControllable } from "./internal/controllable";
import { cx } from "./internal/cx";
import { useRefraction } from "./internal/refraction";

export interface InputProps extends Omit<InputHTMLAttributes<HTMLInputElement>, "value" | "defaultValue" | "onChange" | "size"> {
  value?: string;
  defaultValue?: string;
  onValueChange?: (value: string) => void;
  /** Shown before the text, such as a person or envelope glyph. */
  icon?: ReactNode;
  /** Shown after the text, at the field's far end: the key that brings the caret to it, a unit, a button. */
  trailing?: ReactNode;
  /** Whether it has a button that clears it, once it has text. A search field does unless this is `false`. */
  clearable?: boolean;
  /** Its height: `sm` 28, `md` 32 or `lg` 40 px. With none, its own, or the `size` of the Modal it's in. */
  size?: "sm" | "md" | "lg";
}

export const Input: ForwardRefExoticComponent<InputProps & RefAttributes<HTMLInputElement>> = /* @__PURE__ */ forwardRef<
  HTMLInputElement,
  InputProps
>(function Input(
  { value: valueProp, defaultValue = "", onValueChange, icon, trailing, clearable, size, className, style, ...props },
  forwardedRef,
) {
  const rootRef = useRef<HTMLDivElement>(null);
  const inputRef = useRef<HTMLInputElement>(null);
  const [value, setValue] = useControllable(valueProp, defaultValue, onValueChange);
  const pressed = useRef(false);
  useImperativeHandle(forwardedRef, () => inputRef.current!);
  useRefraction(rootRef);

  return (
    <div
      ref={rootRef}
      className={cx("lg-glass lg-input", className)}
      style={style}
      data-size={size}
      // Reached by the keyboard it shows a ring, as any control does. Pressed, the caret says enough.
      onPointerDownCapture={() => (pressed.current = true)}
      onFocus={(event) => {
        if (event.target === inputRef.current) rootRef.current?.toggleAttribute("data-focus-ring", !pressed.current);
        pressed.current = false;
      }}
      onBlur={(event) => {
        if (event.target === inputRef.current) rootRef.current?.removeAttribute("data-focus-ring");
        pressed.current = false;
      }}
      // A press on the icon or the field's edge is a press on the field. Left to itself the press
      // would take the focus straight back off the input.
      onMouseDown={(event) => {
        const at = event.target as Element;
        if (at === inputRef.current || at.closest("button")) return;
        event.preventDefault();
        inputRef.current?.focus();
      }}
    >
      {icon == null ? null : <span className="lg-input-icon">{icon}</span>}
      <input ref={inputRef} value={value} onChange={(event) => setValue(event.currentTarget.value)} {...props} />
      {trailing == null || trailing === false ? null : <span className="lg-input-trailing">{trailing}</span>}
      {(clearable ?? props.type === "search") && value && !props.disabled ? (
        <button
          type="button"
          className="lg-input-clear"
          aria-label="Clear"
          onPointerDown={(event) => event.preventDefault()}
          onClick={() => {
            setValue("");
            inputRef.current?.focus();
          }}
        >
          <svg viewBox="0 0 16 16" fill="currentColor" fillRule="evenodd" aria-hidden>
            <path d="M8 1a7 7 0 1 0 0 14A7 7 0 0 0 8 1ZM8.00 8.99 9.80 10.79 10.79 9.80 8.99 8.00 10.79 6.20 9.80 5.21 8.00 7.01 6.20 5.21 5.21 6.20 7.01 8.00 5.21 9.80 6.20 10.79Z" />
          </svg>
        </button>
      ) : null}
    </div>
  );
});
