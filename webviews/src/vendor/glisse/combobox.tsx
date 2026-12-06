// Glisse by Kelvin Zhang (0kzh), https://github.com/0kzh/glisse at 91ea5e93786588b57c952ba28add1a4192caecc0.
// MIT License, Copyright (c) 2026 Kelvin Zhang: see LICENSE in this folder. Vendored source; see README.md.

import {
  forwardRef,
  useEffect,
  useId,
  useImperativeHandle,
  useRef,
  useState,
  type CSSProperties,
  type ForwardRefExoticComponent,
  type InputHTMLAttributes,
  type JSX,
  type KeyboardEvent,
  type ReactNode,
  type RefAttributes,
  type RefObject,
} from "react";
import { createPortal } from "react-dom";

import { Input } from "./input";
import { useControllable } from "./internal/controllable";
import { cx } from "./internal/cx";
import { useLayout } from "./internal/layout";
import { quiet, unseen } from "./internal/lens";
import { kindOf, rehearsing, useRefraction } from "./internal/refraction";
import { createSpring, type Spring } from "./internal/spring";

export interface ComboboxItem {
  value: string;
  /** What it reads as, in the list and in the field. Defaults to its value. */
  label?: string;
  disabled?: boolean;
}

export interface ComboboxProps extends Omit<InputHTMLAttributes<HTMLInputElement>, "value" | "defaultValue" | "onChange" | "size"> {
  items: ComboboxItem[];
  /** The chosen item's value, or null with none chosen, when controlled. */
  value?: string | null;
  /** The value it starts with, when uncontrolled. */
  defaultValue?: string | null;
  onValueChange?: (value: string | null) => void;
  /** What's typed in the field, when controlled. */
  inputValue?: string;
  /** Called as what's typed changes, as to fetch the items that match it. */
  onInputValueChange?: (text: string) => void;
  /** Whether an item is listed for what's typed. Defaults to its label holding it, in either case. */
  filter?: (item: ComboboxItem, text: string) => boolean;
  /** Its field's height: `sm` 28, `md` 32 or `lg` 40 px. With none, its own, or the `size` of the Modal it's in. */
  size?: "sm" | "md" | "lg";
  /** What the list says when nothing matches. */
  empty?: ReactNode;
  /** Shown before the text, such as a magnifying glass. */
  icon?: ReactNode;
  style?: CSSProperties;
}

type Phase = "closed" | "ahead" | "open" | "leaving";

interface Motion extends Spring {
  open(): void;
  close(): void;
}

const GAP = 6;
const STEPS = 12;
/** The size the list starts out of the field at, of its own. */
const START = 0.5;
/** How far open the list is by the time its glass has faded in whole. */
const FADE = 0.5;
/** The spring the list opens and closes on, its stiffness and damping: quick, and straight to rest. */
const SPRING = [1296, 72] as const;
/** How fast the list is thrown out of the field, in openings a second: moving from its first frame. */
const THROW = 8;
/** How far back towards the field the list goes as it closes, of an opening: it's faded out by there. */
const GIVE = 0.2;
const labelOf = (item: ComboboxItem) => item.label ?? item.value;
const holds = (item: ComboboxItem, text: string) => labelOf(item).toLowerCase().includes(text.trim().toLowerCase());

// The list's glass, there only while the list is: it bends what's behind it
// as a menu's card does (see menu.tsx).
function Surface({ at }: { at: RefObject<HTMLSpanElement | null> }): JSX.Element {
  useRefraction(at);
  return <span ref={at} className="lg-glass lg-menu-surface" aria-hidden />;
}

/**
 * A field of glass that lists what matches as it's typed in, to choose one
 * of: the list is a card of glass under the field, or over it where there's
 * more room.
 */
export const Combobox: ForwardRefExoticComponent<ComboboxProps & RefAttributes<HTMLInputElement>> = /* @__PURE__ */ forwardRef<
  HTMLInputElement,
  ComboboxProps
>(function Combobox(
  {
    items,
    value: controlled,
    defaultValue = null,
    onValueChange,
    inputValue,
    onInputValueChange,
    filter = holds,
    empty = "No results",
    name,
    className,
    style,
    onKeyDown,
    onBlur,
    onClick,
    ...props
  },
  forwardedRef,
) {
  const id = useId();
  const rootRef = useRef<HTMLDivElement>(null);
  const inputRef = useRef<HTMLInputElement>(null);
  const cardRef = useRef<HTMLDivElement>(null);
  const surfaceRef = useRef<HTMLSpanElement>(null);
  const listRef = useRef<HTMLDivElement>(null);
  const plateRef = useRef<HTMLSpanElement>(null);
  const litRef = useRef(false);
  const springRef = useRef<Motion | null>(null);
  const placeRef = useRef<(() => void) | null>(null);
  useImperativeHandle(forwardedRef, () => inputRef.current!);

  const [value, setValue] = useControllable<string | null>(controlled, defaultValue, onValueChange);
  const chosen = items.find((item) => item.value === value);
  const [text, setText] = useControllable(inputValue, chosen ? labelOf(chosen) : "", onInputValueChange);
  const [phase, setPhase] = useState<Phase>("closed");
  // The list is whole until something's typed: opened on a choice, it shows what else there is.
  const [typed, setTyped] = useState(false);
  const [active, setActive] = useState<string | null>(null);
  const open = phase === "open";
  const mounted = phase !== "closed";
  const ahead = phase === "ahead";
  // Where the card is first laid out: under the field, as it's placed once
  // it's there (below), for its glass to find what's behind it from the start.
  const laid = useRef<CSSProperties | undefined>(undefined);
  if (!mounted) laid.current = undefined;
  else if (!laid.current) {
    const field = rootRef.current?.getBoundingClientRect();
    laid.current = field && { left: field.left, top: field.bottom + GAP, width: field.width };
  }
  const listed = typed && text.trim() ? items.filter((item) => filter(item, text)) : items;
  const reachable = listed.filter((item) => !item.disabled);
  const activeItem = open ? reachable.find((item) => item.value === active) : undefined;
  const optionId = (item: ComboboxItem) => `${id}-option-${items.indexOf(item)}`;

  // Chosen from outside, the field reads as the choice: as it does once the
  // choice's item arrives, where the items are fetched after the value is set.
  const label = chosen ? labelOf(chosen) : null;
  const read = useRef({ value, label });
  useEffect(() => {
    if (read.current.value === value && read.current.label === label) return;
    read.current = { value, label };
    if (!open && text !== (label ?? "")) setText(label ?? "");
  });

  // A form's reset puts the field back to what it started as, and says so.
  const latest = useRef({ value, defaultValue, items, setValue, setText });
  latest.current = { value, defaultValue, items, setValue, setText };
  useEffect(() => {
    const input = inputRef.current!;
    const form = input.form;
    if (!form) return;
    const reset = () =>
      // Once the form has reset it.
      setTimeout(() => {
        const { value, defaultValue, items, setValue, setText } = latest.current;
        const item = items.find((item) => item.value === defaultValue);
        const label = item ? labelOf(item) : "";
        read.current = { value: defaultValue, label: item ? label : null };
        if (value !== defaultValue) setValue(defaultValue);
        setText(label);
        input.value = label;
        setTyped(false);
        setPhase((now) => (now === "open" ? "leaving" : now));
      });
    form.addEventListener("reset", reset);
    return () => form.removeEventListener("reset", reset);
  }, []);

  // Drawn once while the page is idle, so that its first opening isn't held
  // up (see menu.tsx): by what a browser readies to draw the list, and by its
  // glass's lens, which is drawn for it then.
  const drawn = useRef<((drew?: boolean) => void) | null>(null);
  const phaseNow = useRef(phase);
  useEffect(() => {
    phaseNow.current = phase;
    if (ahead) return;
    drawn.current?.(true);
    drawn.current = null;
  });
  useEffect(
    () =>
      rehearsing(
        (done) => {
          if (quiet() || phaseNow.current !== "closed" || unseen(rootRef.current!)) return done();
          drawn.current = done;
          setPhase("ahead");
        },
        () => setPhase((now) => (now === "ahead" ? "closed" : now)),
        () => `combobox|${latest.current.items.length}|${rootRef.current!.offsetWidth}|${kindOf(rootRef.current!)}`,
        rootRef.current,
      ),
    [],
  );

  const show = (at: string | null = chosen && !chosen.disabled ? chosen.value : null) => {
    setTyped(false);
    setActive(at);
    setPhase("open");
  };

  // Left without a choice made, the field goes back to the one it had: emptied, it has none.
  const leave = () => {
    setPhase((now) => (now === "open" ? "leaving" : now));
    setTyped(false);
    if (text.trim() === "") {
      if (value !== null) {
        read.current = { value: null, label: null };
        setValue(null);
      }
      if (text !== "") setText("");
    } else if (text !== (label ?? "")) {
      setText(label ?? "");
    }
  };

  const choose = (item: ComboboxItem) => {
    read.current = { value: item.value, label: labelOf(item) };
    if (item.value !== value) setValue(item.value);
    if (text !== labelOf(item)) setText(labelOf(item));
    setTyped(false);
    setPhase("leaving");
  };

  const key = (event: KeyboardEvent<HTMLInputElement>) => {
    onKeyDown?.(event);
    // A key pressed while text is being composed is the input method's: Enter there takes what's composed.
    if (event.defaultPrevented || event.nativeEvent.isComposing || event.keyCode === 229) return;
    if (event.key === "ArrowDown" || event.key === "ArrowUp") {
      event.preventDefault();
      const down = event.key === "ArrowDown";
      if (!open) {
        const all = items.filter((item) => !item.disabled);
        return show(chosen && !chosen.disabled ? chosen.value : ((down ? all[0] : all[all.length - 1])?.value ?? null));
      }
      if (!reachable.length) return;
      const index = reachable.findIndex((item) => item.value === active);
      const next = index < 0 ? (down ? 0 : reachable.length - 1) : (index + (down ? 1 : -1) + reachable.length) % reachable.length;
      setActive(reachable[next]!.value);
    } else if (event.key === "Enter") {
      if (!activeItem) return;
      event.preventDefault();
      choose(activeItem);
    } else if (event.key === "Escape") {
      if (!open) return;
      // The list's to close, not what the field is in.
      event.preventDefault();
      event.stopPropagation();
      leave();
    }
  };

  useEffect(() => {
    if (!mounted) return;
    const root = rootRef.current!;
    const card = cardRef.current!;
    // Over everything, a dialog's card as well, which would cut it off.
    if (typeof card.showPopover === "function" && !card.hasAttribute("popover")) {
      card.setAttribute("popover", "manual");
      try {
        card.showPopover();
      } catch {
        // Left where it is: without this, it would be hidden as a popover that isn't shown.
        card.removeAttribute("popover");
      }
    }
    let over: boolean | null = null;
    // On a phone less than the window can be seen: the keyboard covers its foot, and zoomed in or panned it's a
    // part of it. The list opens in what's left, or it's cut off by what covers the rest.
    const view = window.visualViewport;
    const place = () => {
      const field = root.getBoundingClientRect();
      // Where a fixed thing is put and where a thing is found aren't always measured from the same place. On iOS
      // with the keyboard up, what's fixed is put from the top of the whole window, and what's on the page is found
      // from the top of the part of it that's seen. The card is fixed, so it says how far apart the two are.
      const set = getComputedStyle(card);
      const found = card.getBoundingClientRect();
      const [dx, dy] = [found.left - parseFloat(set.left), found.top - parseFloat(set.top)].map((by) => (Number.isFinite(by) ? by : 0)) as [number, number];
      const [top, bottom] = view ? [view.offsetTop + dy, view.offsetTop + dy + view.height] : [0, innerHeight];
      const below = bottom - field.bottom - GAP - 8;
      const above = field.top - top - GAP - 8;
      // On the side it opened on, whatever it comes to hold.
      over ??= card.offsetHeight > below && above > below;
      card.dataset.side = over ? "top" : "bottom";
      card.style.left = `${field.left - dx}px`;
      card.style.width = `${field.width}px`;
      card.style.top = over ? "auto" : `${field.bottom + GAP - dy}px`;
      // From the foot of what it's laid out in, which is the window whatever is seen of it (and is without a scrollbar's depth).
      card.style.bottom = over ? `${(document.documentElement.clientHeight || innerHeight) - field.top + GAP + dy}px` : "auto";
      card.style.setProperty("--lg-combobox-room", `${Math.max(80, over ? above : below)}px`);
    };
    // As much of the window comes or goes at once when a keyboard does: the list takes its side again.
    const fit = () => {
      over = null;
      place();
    };
    place();
    placeRef.current = place;
    addEventListener("scroll", place, true);
    addEventListener("resize", place);
    view?.addEventListener("resize", fit);
    view?.addEventListener("scroll", place);

    const surface = surfaceRef.current!;
    const list = listRef.current!;
    const clamp = (at: number) => Math.min(1, Math.max(0, at));
    // The list comes out of the field as one thing, as a Mac's results do
    // under its search field: the glass and what it lists at one scale, about
    // the field's side of it, thrown out and easing to rest, fading in over
    // the first of it. Closing, it fades where it is, drawn a little back.
    // The glass and what's on it fade apart: faded as one, the glass would
    // have only the card to bend.
    let at = 0;
    // Where it's faded out by, once it's been closed.
    let gone: number | null = null;
    const shape = createSpring(0, ...SPRING, (value) => {
      at = value;
      const t = clamp(value);
      const settled = value === 1;
      const fade = gone === null ? 1 : clamp((value - gone) / GIVE);
      const scale = settled ? "" : `scale(${START + (1 - START) * t})`;
      surface.style.transform = scale;
      list.style.transform = scale;
      surface.style.opacity = String(clamp(t / FADE) * fade);
      list.style.opacity = String(clamp((t - 0.2) / 0.6) * fade * fade);
      list.style.filter = t === 1 ? "" : `blur(${4 * (1 - t)}px)`;
      if (card.dataset.phase === "leaving" && fade < 0.03) setPhase((now) => (now === "leaving" ? "closed" : now));
    });
    const spring: Motion = {
      ...shape,
      // Opened again as it closes, it fades back in the way it was fading out.
      open: () => shape.set(1, false, at < 0.05 ? THROW : undefined),
      close() {
        gone = at - GIVE;
        shape.set(gone);
      },
    };
    springRef.current = spring;
    spring.paint();
    let frame = 0;
    if (ahead) {
      // A step further open each frame, however long the frame takes, so every stage is drawn; then gone.
      let step = 0;
      frame = requestAnimationFrame(function next() {
        if (step === STEPS) return setPhase((now) => (now === "ahead" ? "closed" : now));
        spring.set(++step / STEPS, true);
        frame = requestAnimationFrame(next);
      });
    } else spring.open();
    card.inert = ahead;
    return () => {
      cancelAnimationFrame(frame);
      spring.stop();
      springRef.current = null;
      placeRef.current = null;
      removeEventListener("scroll", place, true);
      removeEventListener("resize", place);
      view?.removeEventListener("resize", fit);
      view?.removeEventListener("scroll", place);
    };
  }, [mounted, ahead]);

  useEffect(() => {
    const spring = springRef.current;
    if (!spring) return;
    if (phase === "open") spring.open();
    else if (phase === "leaving") spring.close();
  }, [phase]);

  useEffect(() => placeRef.current?.(), [listed.length]);

  const activeId = activeItem ? optionId(activeItem) : undefined;

  // The lit option is a plate that slides from one to the next, as in a menu:
  // the first lights up in place.
  useLayout(() => {
    const plate = plateRef.current;
    const row = plate && activeId ? document.getElementById(activeId) : null;
    if (!plate || !row) {
      if (plate) plate.style.opacity = "0";
      litRef.current = false;
      return;
    }
    const first = !litRef.current;
    litRef.current = true;
    plate.style.height = `${row.offsetHeight}px`;
    if (first) plate.style.transition = "none";
    plate.style.transform = `translateY(${row.offsetTop}px)`;
    plate.style.opacity = "1";
    if (first) {
      void plate.offsetWidth;
      plate.style.transition = "";
    }
  }, [activeId, listed, mounted]);
  useEffect(() => {
    if (activeId) document.getElementById(activeId)?.scrollIntoView?.({ block: "nearest" });
  }, [activeId]);

  return (
    <div ref={rootRef} className={cx("lg-combobox", className)} style={style} data-disabled={props.disabled ? "" : undefined}>
      <Input
        ref={inputRef}
        role="combobox"
        aria-haspopup="listbox"
        aria-expanded={open}
        aria-controls={open ? `${id}-list` : undefined}
        aria-autocomplete="list"
        aria-activedescendant={activeId}
        autoComplete="off"
        autoCorrect="off"
        spellCheck={false}
        {...props}
        className="lg-combobox-field"
        value={text}
        onValueChange={(next) => {
          setText(next);
          setTyped(true);
          const matches = next.trim() ? items.filter((item) => filter(item, next)) : items;
          setActive(next.trim() ? (matches.find((item) => !item.disabled)?.value ?? null) : null);
          setPhase("open");
        }}
        onKeyDown={key}
        onClick={(event) => {
          onClick?.(event);
          if (!open && !event.defaultPrevented) show();
        }}
        onBlur={(event) => {
          onBlur?.(event);
          leave();
        }}
      />
      <button
        type="button"
        className="lg-combobox-toggle"
        tabIndex={-1}
        aria-label="Show options"
        aria-expanded={open}
        disabled={props.disabled}
        onMouseDown={(event) => event.preventDefault()}
        onClick={() => {
          inputRef.current?.focus();
          if (open) leave();
          else show();
        }}
      >
        <svg viewBox="0 0 16 16" width="16" height="16" fill="none" stroke="currentColor" strokeWidth="1.75" strokeLinecap="round" strokeLinejoin="round" aria-hidden>
          <path d="M4.5 6.5 8 10l3.5-3.5" />
        </svg>
      </button>
      {name != null && <input type="hidden" name={name} value={value ?? ""} disabled={props.disabled} />}
      {mounted &&
        // Out of whatever glass the field is in, which is all its own glass would see behind it,
        // though within a dialog that holds the page: outside it, it couldn't be pressed.
        createPortal(
        <div
          ref={cardRef}
          className="lg-combobox-card"
          data-phase={phase}
          data-lg-extent=""
          aria-hidden={ahead || undefined}
          style={laid.current}
          data-theme={rootRef.current?.closest("[data-theme]")?.getAttribute("data-theme") ?? undefined}
          onMouseDown={(event) => event.preventDefault()}
        >
          <Surface at={surfaceRef} />
          <div
            ref={listRef}
            id={`${id}-list`}
            role="listbox"
            aria-label={props["aria-label"]}
            aria-labelledby={props["aria-labelledby"]}
            className="lg-combobox-list"
          >
            <span ref={plateRef} className="lg-menu-plate" aria-hidden />
            {listed.map((item) => (
              <div
                key={item.value}
                id={optionId(item)}
                role="option"
                aria-selected={item.value === value}
                aria-disabled={item.disabled || undefined}
                className="lg-combobox-option"
                data-active={activeItem === item ? "" : undefined}
                onPointerMove={() => !item.disabled && active !== item.value && setActive(item.value)}
                onClick={() => !item.disabled && choose(item)}
              >
                <span>{labelOf(item)}</span>
                {item.value === value && (
                  <svg viewBox="0 0 16 16" width="16" height="16" fill="none" stroke="currentColor" strokeWidth="1.75" strokeLinecap="round" strokeLinejoin="round" aria-hidden>
                    <path d="m3.5 8.5 3 3 6-7" />
                  </svg>
                )}
              </div>
            ))}
            {!listed.length && <div className="lg-combobox-empty">{empty}</div>}
          </div>
        </div>,
          rootRef.current?.closest("dialog") ?? document.body,
        )}
    </div>
  );
});
