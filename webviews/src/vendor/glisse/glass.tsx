// Glisse by Kelvin Zhang (0kzh), https://github.com/0kzh/glisse at 91ea5e93786588b57c952ba28add1a4192caecc0.
// MIT License, Copyright (c) 2026 Kelvin Zhang: see LICENSE in this folder. Vendored source; see README.md.

import {
  forwardRef,
  useImperativeHandle,
  useRef,
  type CSSProperties,
  type ForwardRefExoticComponent,
  type HTMLAttributes,
  type RefAttributes,
} from "react";

import { cx } from "./internal/cx";
import { usePress } from "./internal/press";
import { useRefraction } from "./internal/refraction";

export interface GlassProps extends HTMLAttributes<HTMLDivElement> {
  /**
   * Which of Apple's two glasses it is. `regular` frosts what's behind it, so
   * what's on it reads over anything. `clear` lets what's behind it through,
   * bent at its rim but hardly softened: for over pictures and video, with
   * bold content on it. Left out, it's the glass every Glisse control is made of.
   */
  variant?: "regular" | "clear";
  /** Whether it answers a press as a control's glass does: it lights up under the pointer, grows, and flexes after a drag. */
  interactive?: boolean;
  /** A colour that tints the glass. */
  tint?: string;
}

/**
 * The material itself, as SwiftUI's `glassEffect`: a surface that bends,
 * frosts and lights what's behind it, in the shape its border radius gives it.
 */
export const Glass: ForwardRefExoticComponent<GlassProps & RefAttributes<HTMLDivElement>> = /* @__PURE__ */ forwardRef<
  HTMLDivElement,
  GlassProps
>(function Glass({ variant, interactive = false, tint, className, style, ...props }, forwardedRef) {
  const ref = useRef<HTMLDivElement>(null);
  useImperativeHandle(forwardedRef, () => ref.current!);
  usePress(ref, interactive);
  useRefraction(ref);
  return (
    <div
      ref={ref}
      className={cx("lg-glass", className)}
      data-variant={variant}
      data-interactive={interactive ? "" : undefined}
      data-tint={tint ? "" : undefined}
      style={tint ? ({ ...style, "--lg-tint": tint } as CSSProperties) : style}
      {...props}
    />
  );
});
