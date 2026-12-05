// Glisse by Kelvin Zhang (0kzh), https://github.com/0kzh/glisse at 91ea5e93786588b57c952ba28add1a4192caecc0.
// MIT License, Copyright (c) 2026 Kelvin Zhang: see LICENSE in this folder. Vendored source; see README.md.

import {
  forwardRef,
  useEffect,
  useImperativeHandle,
  useRef,
  useState,
  type ButtonHTMLAttributes,
  type CSSProperties,
  type ForwardRefExoticComponent,
  type ReactNode,
  type RefAttributes,
} from "react";

import { cx } from "./internal/cx";
import { useLayout } from "./internal/layout";
import { usePress } from "./internal/press";
import { useRefraction } from "./internal/refraction";
import { createSpring, type Spring } from "./internal/spring";
import { Spinner } from "./spinner";

export interface ButtonProps extends ButtonHTMLAttributes<HTMLButtonElement> {
  /** Shown before the label. On its own, the button is a circle; give it an `aria-label`. */
  icon?: ReactNode;
  /** `glass` is clear; `filled` fills it with the accent colour, for the primary action. */
  variant?: "glass" | "filled";
  /** Marks an action that deletes or can't be undone: red glass, with a white label. */
  destructive?: boolean;
  /** Any CSS colour. Tints a glass button's label, a filled button's fill, or a destructive button's glass. */
  tint?: string;
  /** Whether it's busy with what it was pressed for. A Spinner takes its icon's place; it keeps its look and its focus, and takes no presses. */
  loading?: boolean;
  /** Its height: `sm` 28, `md` 32 or `lg` 40 px. With none, its own, or the `size` of the Modal it's in. */
  size?: "sm" | "md" | "lg";
}

/** How wide it's laid out, to the fraction of a pixel, whatever a press has scaled it to. */
const widthOf = (el: HTMLElement): number => parseFloat(getComputedStyle(el).width) || el.offsetWidth;

export const Button: ForwardRefExoticComponent<ButtonProps & RefAttributes<HTMLButtonElement>> = /* @__PURE__ */ forwardRef<
  HTMLButtonElement,
  ButtonProps
>(function Button(
  { icon, variant = "glass", destructive, tint, loading, size, children, className, style, type = "button", onClick, ...props },
  forwardedRef,
) {
  const ref = useRef<HTMLButtonElement>(null);
  useImperativeHandle(forwardedRef, () => ref.current!);
  usePress(ref);
  useRefraction(ref);

  // Its spinner slides in ahead of a label that had no icon, and out again
  // once it's done; it takes an icon's place at once.
  const slides = icon == null && children != null;
  const [spin, setSpin] = useState<"in" | "out" | null>(loading ? "in" : null);
  if (loading && spin !== "in") setSpin("in");
  else if (!loading && spin === "in") setSpin(slides ? "out" : null);
  if (spin) icon = <Spinner size="sm" aria-hidden className="lg-button-spinner" data-slide={slides ? "" : undefined} />;

  // How far its spinner has come in, from 0 to 1, and how wide it's drawn
  // while its width is on the way to what it now holds.
  const springs = useRef<{ spin: Spring; width: Spring; spun: number; goal: number } | null>(null);
  const rest = useRef("");
  // What it last held, and how wide that was: read as it's about to hold
  // something else, while the page still shows the old.
  const shown = useRef<unknown[] | null>(null);
  const natural = useRef<number | null>(null);
  const holds = [children, icon, loading, size, spin];
  if (ref.current && shown.current?.some((held, i) => held !== holds[i]) && !ref.current.hasAttribute("data-morphing")) {
    natural.current = widthOf(ref.current);
  }

  useEffect(() => {
    const el = ref.current!;
    const settle = () => {
      el.removeAttribute("data-morphing");
      el.style.width = rest.current;
    };
    const held = {
      spun: 1,
      goal: 0,
      spin: createSpring(1, 600, 46, (value) => {
        if (value === held.spun) {
          el.style.removeProperty("--lg-spin");
          if (!value) setSpin((now) => (now === "out" ? null : now));
        } else el.style.setProperty("--lg-spin", String(Math.min(1, Math.max(0, value))));
      }),
      width: createSpring(0, 600, 46, (value) => {
        if (value === held.goal) settle();
        else el.style.width = `${value}px`;
      }),
    };
    springs.current = held;

    return () => {
      held.spin.stop();
      held.width.stop();
      el.style.removeProperty("--lg-spin");
      if (el.hasAttribute("data-morphing")) settle();
      springs.current = null;
    };
  }, []);

  const entered = useRef(spin);
  useLayout(() => {
    const held = springs.current;
    const before = entered.current;
    entered.current = spin;
    if (!held || before === spin || !spin) return;
    held.spun = spin === "in" ? 1 : 0;
    if (before === null) held.spin.set(0, true);
    held.spin.set(held.spun);
  }, [spin]);

  useLayout(() => {
    const el = ref.current!;
    const held = springs.current;
    const before = natural.current;
    const first = shown.current === null;
    shown.current = holds;
    natural.current = null;
    if (!held || first || (before === null && !el.hasAttribute("data-morphing"))) return;

    const moving = el.hasAttribute("data-morphing");
    const from = moving ? widthOf(el) : before!;
    if (moving) el.style.width = rest.current;
    else rest.current = el.style.width;
    // Measured as it'll be once its spinner is all the way in, or out.
    const spun = el.style.getPropertyValue("--lg-spin");
    if (spin) el.style.setProperty("--lg-spin", spin === "out" ? "0" : "1");
    const to = widthOf(el);
    if (spun) el.style.setProperty("--lg-spin", spun);
    else el.style.removeProperty("--lg-spin");

    if (!to || !from || from === to) {
      if (moving) {
        held.goal = to;
        held.width.set(to, true);
      }
      return;
    }
    el.setAttribute("data-morphing", "");
    el.style.width = `${from}px`;
    held.goal = to;
    if (!moving) held.width.set(from, true);
    held.width.set(to);
  }, [children, icon, loading, size, spin]);

  return (
    <button
      ref={ref}
      type={type}
      className={cx("lg-glass lg-button", className)}
      data-icon={icon == null ? undefined : children == null ? "only" : ""}
      data-variant={variant === "glass" ? undefined : variant}
      data-destructive={destructive ? "" : undefined}
      data-tint={tint ? "" : undefined}
      data-size={size}
      data-loading={loading ? "" : undefined}
      aria-busy={loading || undefined}
      aria-disabled={loading || undefined}
      onClick={
        loading
          ? // Enter and Space still reach it, as it keeps its focus.
            (event) => event.preventDefault()
          : onClick
      }
      style={tint ? ({ ...style, "--lg-tint": tint } as CSSProperties) : style}
      {...props}
    >
      {icon}
      {children}
    </button>
  );
});
