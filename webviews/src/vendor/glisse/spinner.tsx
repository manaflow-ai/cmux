// Glisse by Kelvin Zhang (0kzh), https://github.com/0kzh/glisse at 91ea5e93786588b57c952ba28add1a4192caecc0.
// MIT License, Copyright (c) 2026 Kelvin Zhang: see LICENSE in this folder. Vendored source; see README.md.

import { forwardRef, type ForwardRefExoticComponent, type HTMLAttributes, type RefAttributes } from "react";

import { cx } from "./internal/cx";

export interface SpinnerProps extends HTMLAttributes<HTMLSpanElement> {
  /** How wide it is: 16, 20 or 32 px. */
  size?: "sm" | "md" | "lg";
}

const SPOKES = [0, 1, 2, 3, 4, 5, 6, 7];

/** Spokes that light in turn while something of unknown length goes on, as a macOS spinning progress indicator. */
export const Spinner: ForwardRefExoticComponent<SpinnerProps & RefAttributes<HTMLSpanElement>> = /* @__PURE__ */ forwardRef<
  HTMLSpanElement,
  SpinnerProps
>(function Spinner({ size, className, ...props }, ref) {
  return (
    <span
      ref={ref}
      role="progressbar"
      aria-label={props["aria-labelledby"] ? undefined : "Loading"}
      className={cx("lg-spinner", className)}
      data-size={size}
      {...props}
    >
      {SPOKES.map((spoke) => (
        <span key={spoke} aria-hidden />
      ))}
    </span>
  );
});
