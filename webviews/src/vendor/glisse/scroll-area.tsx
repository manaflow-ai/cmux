// Glisse by Kelvin Zhang (0kzh), https://github.com/0kzh/glisse at 91ea5e93786588b57c952ba28add1a4192caecc0.
// MIT License, Copyright (c) 2026 Kelvin Zhang: see LICENSE in this folder. Vendored source; see README.md.

import { forwardRef, useImperativeHandle, useRef, type CSSProperties, type ForwardRefExoticComponent, type HTMLAttributes, type RefAttributes } from "react";

import { cx } from "./internal/cx";
import { ScrollEdges } from "./internal/scroll";

export interface ScrollAreaProps extends HTMLAttributes<HTMLDivElement> {
  /**
   * How deep the bar that lies over its top is, in px or as a CSS length.
   * What it holds starts under the bar, and softens as it scrolls up behind
   * it. With none, it softens at its top edge alone.
   */
  bar?: number | string;
  /**
   * How deep what lies over its bottom is, such as a sidebar's footer. What
   * it holds ends above it, and softens as it scrolls down behind it.
   */
  foot?: number | string;
}

/**
 * A view that scrolls under a bar, as a window's content does under its
 * toolbar on macOS: what passes behind the bar is blurred and faded down to
 * a line at the bar's foot, and the scroller starts below it. `className`
 * and `style` size the area; everything else, and the ref, is the view's
 * that scrolls.
 */
export const ScrollArea: ForwardRefExoticComponent<ScrollAreaProps & RefAttributes<HTMLDivElement>> = forwardRef<HTMLDivElement, ScrollAreaProps>(
  function ScrollArea({ bar, foot, className, style, children, ...props }, ref) {
    const view = useRef<HTMLDivElement>(null);
    useImperativeHandle(ref, () => view.current!, []);
    const length = (value: number | string) => (typeof value === "number" ? `${value}px` : value);
    const depth = {
      ...(bar == null ? undefined : { "--lg-edge-top-size": length(bar) }),
      ...(foot == null ? undefined : { "--lg-edge-bottom-size": length(foot) }),
    } as CSSProperties;
    return (
      <div
        className={cx("lg-scroll lg-scroll-area", className)}
        data-bar={bar == null ? undefined : ""}
        data-foot={foot == null ? undefined : ""}
        style={{ ...depth, ...style }}
      >
        <div {...props} ref={view} className="lg-scroll-view">
          {children}
        </div>
        <ScrollEdges view={view} bar={bar != null} foot={foot != null} />
      </div>
    );
  },
);
