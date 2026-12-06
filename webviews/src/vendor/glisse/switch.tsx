// Glisse by Kelvin Zhang (0kzh), https://github.com/0kzh/glisse at 91ea5e93786588b57c952ba28add1a4192caecc0.
// MIT License, Copyright (c) 2026 Kelvin Zhang: see LICENSE in this folder. Vendored source; see README.md.

import {
  forwardRef,
  useEffect,
  useImperativeHandle,
  useRef,
  type ButtonHTMLAttributes,
  type ForwardRefExoticComponent,
  type RefAttributes,
} from "react";

import { useControllable } from "./internal/controllable";
import { cx } from "./internal/cx";
import { held } from "./internal/hold";
import { boxUnits, createLens, liftAhead, quiet, understudy, unseen, type LensOptions } from "./internal/lens";
import { kindOf, rehearsing, type Rehearsal } from "./internal/refraction";
import { createOpticLens, drawsGlass, type Optic } from "./internal/optics";
import { createSpring, prefersReducedMotion, type Spring } from "./internal/spring";

export interface SwitchProps
  extends Omit<ButtonHTMLAttributes<HTMLButtonElement>, "value" | "defaultValue" | "defaultChecked" | "onChange"> {
  checked?: boolean;
  defaultChecked?: boolean;
  onCheckedChange?: (checked: boolean) => void;
}

// cmux (local change, README.md): macOS Tahoe 44x20 switch geometry (26x16 pill knob, 2px inset -> 14px travel).
const TRAVEL = 14;
const unit = (value: number) => Math.min(1, Math.max(0, value));

// Lifted, the thumb is a lens. As in Aave's switch, it shows the track drawn
// a little smaller, ringed by the glass, and bent at its rim. --lg-switch-bend
// overrides the strength.
const LENS: LensOptions = {
  strength: 0.45,
  strengthProperty: "--lg-switch-bend",
  dispersion: 1,
  depth: 2,
  dome: 6,
  splay: 0.4,
};

// WebKit filters too slowly to keep up with a drag, so there the thumb draws
// the same lens (see optics.ts): the track a little smaller, bent at its rim.
const OPTIC: Optic["tune"] = { depth: 0.35, bend: 0.6, dispersion: 0.5, blur: 1, zoom: 0.8, saturate: 1.45, rim: 0.9 };

const STEPS = 20;

// cmux (local change, README.md): a toggle that is not a drag (a tap, a key, a value set from
// elsewhere) glides the knob (`translate`) and fades the on color (`opacity`) as one Web Animation
// each, on one duration and easing, which the engine runs off the page's main thread. A settings
// write that holds the main thread right after the click then freezes neither, so the knob never
// slides while the color waits, nor stops and snaps (Lawrence 2026-12-03, cmux#74176). The springs
// still follow a drag, frame by frame, as upstream. The curve is the springs' own settle, sampled.
const GLIDE: KeyframeAnimationOptions = { duration: 240, easing: "cubic-bezier(0.2, 0.85, 0.25, 1)" };

/**
 * Draws a switch's first lift ahead of its first press, where it can't be
 * seen, as a bar's is (see segments.tsx): while the page is idle a copy of
 * the switch, all but transparent and out of reach, lifts its thumb once
 * along its track, a step each frame, and is gone. Returns a function that
 * calls it off.
 */
function rehearse(el: HTMLButtonElement, travel: () => number, busy: () => boolean): Rehearsal {
  let copy: HTMLElement | null = null;
  let lens: ReturnType<typeof createLens> | null = null;
  let frame = 0;
  const end = () => {
    cancelAnimationFrame(frame);
    lens?.destroy();
    copy?.remove();
    lens = copy = null;
  };
  const run = (done: (drew?: boolean) => void) => {
    if (quiet() || busy() || unseen(el)) return done();
    copy = understudy(el);
    copy.setAttribute("data-lifted", "");
    const part = (selector: string) => copy!.querySelector<HTMLElement>(selector)!;
    const thumb = part(".lg-switch-thumb");
    // The copy's knob moves by its transform alone (cmux: the live knob's travel is its `translate`).
    thumb.style.translate = "none";
    const face = part(".lg-thumb-face");
    lens = createLens(thumb, part(".lg-switch-inset"), LENS, part(".lg-switch-bed"));
    let step = 0;
    frame = requestAnimationFrame(function next() {
      if (step === STEPS) {
        end();
        return done(true);
      }
      const amount = ++step / STEPS;
      thumb.style.transform = `translate(${amount * travel()}px, -50%) scale(${0.65 + 0.25 * amount})`;
      face.style.opacity = String(1 - 0.85 * amount);
      copy!.style.setProperty("--lg-lift", String(amount));
      lens!.setActive(true);
      lens!.update();
      frame = requestAnimationFrame(next);
    });
  };
  return rehearsing(run, end, () => kindOf(el, el.querySelector(".lg-switch-thumb")!), el);
}

export const Switch: ForwardRefExoticComponent<SwitchProps & RefAttributes<HTMLButtonElement>> = /* @__PURE__ */ forwardRef<
  HTMLButtonElement,
  SwitchProps
>(function Switch(
  { checked: checkedProp, defaultChecked = false, onCheckedChange, className, ...props },
  forwardedRef,
) {
  const ref = useRef<HTMLButtonElement>(null);
  const bedRef = useRef<HTMLSpanElement>(null);
  const trackRef = useRef<HTMLSpanElement>(null);
  const insetRef = useRef<HTMLSpanElement>(null);
  const fillRef = useRef<HTMLSpanElement>(null);
  const insetFillRef = useRef<HTMLSpanElement>(null);
  const thumbRef = useRef<HTMLSpanElement>(null);
  const faceRef = useRef<HTMLSpanElement>(null);
  const [checked, setChecked] = useControllable(checkedProp, defaultChecked, onCheckedChange);
  const travel = TRAVEL;
  const latest = useRef({ checked, setChecked, travel });
  const springs = useRef<{ position: Spring; color: Spring; glide: (to: number) => void } | null>(null);
  const rehearsal = useRef<Rehearsal | null>(null);
  useImperativeHandle(forwardedRef, () => ref.current!);

  useEffect(() => {
    latest.current = { checked, setChecked, travel };
    springs.current?.glide(checked ? 1 : 0);
  }, [checked, setChecked, travel]);

  useEffect(() => {
    springs.current?.position.paint();
  }, [travel]);

  useEffect(() => {
    const el = ref.current!;
    const fills = [fillRef.current!, insetFillRef.current!];
    const thumb = thumbRef.current!;
    const face = faceRef.current!;
    const filtered = () => createLens(thumb, insetRef.current!, LENS, bedRef.current!);
    const drawn = boxUnits() && drawsGlass();
    const lens = drawn
      ? createOpticLens(thumb, null, LENS, {
          layers: () => [trackRef.current!, fillRef.current!],
          replaces: bedRef.current!,
          tune: OPTIC,
          instead: filtered,
        })
      : filtered();
    let x = 0;
    let scale = 0.65;
    let shown = 0;
    // The knob's travel is its own `translate`, apart from the lift's scale in `transform`, so a
    // glide (see GLIDE) animates the one while a spring paints the other.
    const paint = () => {
      thumb.style.transform = `translate(0, -50%) scale(${scale})`;
      thumb.style.translate = `${x}px 0`;
      lens.update();
    };

    const initial = latest.current.checked ? 1 : 0;
    const position = createSpring(initial, 1000, 80, (value) => {
      // cmux (local change, README.md): clamp in paint too so spring velocity never pushes the knob past the track.
      x = unit(value) * latest.current.travel;
      paint();
    });
    const color = createSpring(initial, 1000, 80, (value) => {
      shown = unit(value);
      for (const fill of fills) fill.style.opacity = String(shown);
    });
    const lift = createSpring(0, 2000, 80, (value) => {
      scale = 0.65 + 0.25 * value;
      face.style.opacity = String(1 - 0.85 * unit(value));
      el.style.setProperty("--lg-lift", String(unit(value)));
      el.toggleAttribute("data-lifted", value > 0.01);
      lens.setActive(value > 0.01);
      paint();
    });
    let glides: Animation[] = [];
    const settleGlides = () => {
      for (const animation of glides) animation.finish();
      glides = [];
    };
    const glide = (to: number) => {
      const target = to * latest.current.travel;
      if (x === target && shown === to) return;
      // A glide turned back midway starts where it is drawn now, not where it was headed.
      const now = glides.length ? getComputedStyle(thumb) : null;
      const from = {
        x: now ? parseFloat(now.translate) || 0 : x,
        shown: glides.length && fills[0] ? Number(getComputedStyle(fills[0]).opacity) : shown,
      };
      for (const animation of glides) animation.cancel();
      glides = [];
      position.set(to, true);
      color.set(to, true);
      if (prefersReducedMotion() || typeof thumb.animate !== "function") return;
      if (from.x !== x) glides.push(thumb.animate({ translate: [`${from.x}px 0`, `${x}px 0`] }, GLIDE));
      if (from.shown !== shown)
        for (const fill of fills) glides.push(fill.animate({ opacity: [String(from.shown), String(shown)] }, GLIDE));
    };
    springs.current = { position, color, glide };
    position.paint();
    color.paint();
    lift.paint();

    let gesture: { id: number; x: number; y: number; from: number; moved: boolean; at: number; box: DOMRect; scale: number } | null =
      null;
    let ignoreClick = false;
    // The first lift is readied ahead of the first press: drawn glass by a
    // lift too small to see, a filter's on a copy (see rehearse).
    const busy = () => !!gesture || el.disabled;
    const ready = drawn
      ? liftAhead((amount) => lift.set(amount, true), busy)
      : (rehearsal.current = rehearse(el, () => latest.current.travel, busy));

    const sync = () => glide(latest.current.checked ? 1 : 0);

    const settle = (next?: boolean) => {
      const old = gesture;
      gesture = null;
      lift.set(0);
      if (old && el.hasPointerCapture(old.id)) el.releasePointerCapture(old.id);
      if (next === undefined || next === latest.current.checked) return sync();
      latest.current.setChecked(next);
      requestAnimationFrame(sync);
    };

    const down = (event: PointerEvent) => {
      if (!event.isPrimary || event.button !== 0 || el.disabled) return;
      event.preventDefault();
      // preventDefault also skips the focus a press gives a button (cmux).
      el.focus({ preventScroll: true });
      ignoreClick = false;
      const box = el.getBoundingClientRect();
      gesture = {
        id: event.pointerId,
        x: event.clientX,
        y: event.clientY,
        from: latest.current.checked ? 1 : 0,
        moved: false,
        at: performance.now(),
        box,
        // The pointer moves in the screen's pixels and the thumb in the
        // switch's own: a zoomed or scaled switch's are larger or smaller.
        scale: el.offsetWidth && box.width ? box.width / el.offsetWidth : 1,
      };
      // A press mid-glide takes the knob where the glide ends (cmux, see GLIDE).
      settleGlides();
      el.setPointerCapture(event.pointerId);
      lift.set(1);
    };

    const move = (event: PointerEvent) => {
      if (event.pointerId !== gesture?.id) return;
      const dx = (event.clientX - gesture.x) / gesture.scale;
      const dy = Math.abs(event.clientY - gesture.y);
      // A quick vertical swipe is a scroll; once held, the switch keeps it.
      if (!held(gesture.at, gesture.moved) && dy > 10 && dy > Math.abs(dx) + 4) {
        ignoreClick = true;
        return settle();
      }
      if (!gesture.moved && Math.abs(dx) < 4) return;
      gesture.moved = true;
      const value = gesture.from + dx / latest.current.travel;
      // cmux (local change, README.md): clamp drag strictly to the track [0, 1] so the knob never leaves the track.
      position.set(unit(value));
      color.set(value > 0.5 ? 1 : 0);
    };

    const up = (event: PointerEvent) => {
      if (event.pointerId !== gesture?.id) return;
      ignoreClick = true;
      const { from, x, moved, box, scale } = gesture;
      const value = from + (event.clientX - x) / scale / latest.current.travel;
      // A drag lands where it's let go; a tap only counts on the switch.
      const near = event.clientY >= box.top - 24 && event.clientY <= box.bottom + 24;
      settle(moved ? value > 0.5 : near ? !latest.current.checked : undefined);
    };

    const keep = (event: TouchEvent) => {
      if (gesture && event.cancelable && held(gesture.at, gesture.moved)) event.preventDefault();
    };

    const cancel = () => {
      if (!gesture) return;
      ignoreClick = true;
      settle();
    };

    // A gesture that ended with no click after it (a swipe, a cancel) must not
    // eat the next click a key makes (cmux).
    const key = () => {
      ignoreClick = false;
    };

    const click = () => {
      if (ignoreClick) ignoreClick = false;
      else if (!el.disabled) latest.current.setChecked(!latest.current.checked);
    };

    el.addEventListener("pointerdown", down);
    el.addEventListener("pointermove", move);
    el.addEventListener("pointerup", up);
    el.addEventListener("pointercancel", cancel);
    el.addEventListener("lostpointercapture", cancel);
    el.addEventListener("touchmove", keep, { passive: false });
    el.addEventListener("click", click);
    el.addEventListener("keydown", key);
    return () => {
      springs.current = null;
      rehearsal.current = null;
      ready();
      [position, color, lift].forEach((spring) => spring.stop());
      for (const animation of glides) animation.cancel();
      lens.destroy();
      el.removeEventListener("pointerdown", down);
      el.removeEventListener("pointermove", move);
      el.removeEventListener("pointerup", up);
      el.removeEventListener("pointercancel", cancel);
      el.removeEventListener("lostpointercapture", cancel);
      el.removeEventListener("touchmove", keep);
      el.removeEventListener("click", click);
      el.removeEventListener("keydown", key);
    };
  }, []);

  // A switch that was disabled as the page went idle rehearses once it no longer is.
  useEffect(() => {
    if (!props.disabled) rehearsal.current?.retry();
  }, [props.disabled]);

  return (
    <button
      ref={ref}
      type="button"
      role="switch"
      aria-checked={checked}
      className={cx("lg-switch", className)}
      {...props}
    >
      <span ref={bedRef} className="lg-switch-bed" aria-hidden>
        <span ref={trackRef} className="lg-switch-track">
          <span ref={fillRef} className="lg-switch-fill" />
        </span>
      </span>
      <span ref={insetRef} className="lg-switch-bed lg-switch-inset" aria-hidden>
        <span className="lg-switch-track">
          <span ref={insetFillRef} className="lg-switch-fill" />
        </span>
      </span>
      <span ref={thumbRef} className="lg-switch-thumb" aria-hidden>
        <span ref={faceRef} className="lg-thumb-face" />
      </span>
    </button>
  );
});
