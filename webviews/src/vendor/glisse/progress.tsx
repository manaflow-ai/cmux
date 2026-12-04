// Glisse by Kelvin Zhang (0kzh), https://github.com/0kzh/glisse at 91ea5e93786588b57c952ba28add1a4192caecc0.
// MIT License, Copyright (c) 2026 Kelvin Zhang: see LICENSE in this folder. Vendored source; see README.md.

import { forwardRef, type CSSProperties, type ForwardRefExoticComponent, type HTMLAttributes, type RefAttributes } from "react";

import { cx } from "./internal/cx";

export interface ProgressProps extends HTMLAttributes<HTMLDivElement> {
  /** How far along it is, from 0 to `max`. Left out, it isn't known, and the bar keeps moving. */
  value?: number;
  max?: number;
}

/** A bar that fills as something gets done, as a macOS progress bar. */
export const Progress: ForwardRefExoticComponent<ProgressProps & RefAttributes<HTMLDivElement>> = /* @__PURE__ */ forwardRef<
  HTMLDivElement,
  ProgressProps
>(function Progress({ value, max = 1, className, style, ...props }, ref) {
  const done = value == null ? undefined : Math.min(1, Math.max(0, max > 0 ? value / max : 0));
  return (
    <div
      ref={ref}
      role="progressbar"
      aria-valuemin={0}
      aria-valuemax={max}
      aria-valuenow={value == null ? undefined : Math.min(max, Math.max(0, value))}
      className={cx("lg-progress", className)}
      data-indeterminate={done === undefined ? "" : undefined}
      style={done === undefined ? style : ({ ...style, "--lg-progress": done } as CSSProperties)}
      {...props}
    >
      <span className="lg-progress-fill" />
    </div>
  );
});
