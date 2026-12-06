// Glisse by Kelvin Zhang (0kzh), https://github.com/0kzh/glisse at 91ea5e93786588b57c952ba28add1a4192caecc0.
// MIT License, Copyright (c) 2026 Kelvin Zhang: see LICENSE in this folder. Vendored source; see README.md.

import {
  forwardRef,
  useEffect,
  useId,
  useImperativeHandle,
  useLayoutEffect,
  useRef,
  useState,
  type ForwardRefExoticComponent,
  type HTMLAttributes,
  type ReactNode,
  type RefAttributes,
  type RefObject,
} from "react";

import { cx } from "./internal/cx";
import { AHEAD, hide, lock, useAhead } from "./internal/modal";
import { useRefraction } from "./internal/refraction";
import { createSpring } from "./internal/spring";

export interface DialogProps extends Omit<HTMLAttributes<HTMLDialogElement>, "title"> {
  /** Whether it's open, when controlled. */
  open?: boolean;
  /** Whether it starts open, when uncontrolled. */
  defaultOpen?: boolean;
  /** Called as it asks to open or close: Escape and a press outside ask it to close. */
  onOpenChange?: (open: boolean) => void;
  /** What it asks or says, in a line. Names the dialog. */
  title?: ReactNode;
  /** More about it, under the title. */
  description?: ReactNode;
  /** The buttons along its bottom edge, the one to press last. */
  actions?: ReactNode;
  /** Whether Escape or a press outside closes it. An alert that needs an answer isn't. */
  dismissible?: boolean;
  children?: ReactNode;
}

export interface Latest {
  open: boolean;
  dismissible: boolean;
  ask(open: boolean): void;
  left(): void;
  drawn(): void;
}

export function Card({
  dialog,
  latest,
  ahead,
  open,
  className,
  children,
}: {
  dialog: RefObject<HTMLDialogElement | null>;
  latest: RefObject<Latest>;
  /** Whether it's only being drawn ahead of its first opening: empty, unseen, and gone once it has come in. */
  ahead: boolean;
  open: boolean;
  className?: string;
  children: ReactNode;
}): ReactNode {
  const cardRef = useRef<HTMLDivElement>(null);
  const scrimRef = useRef<HTMLDivElement>(null);
  const shown = useRef<((open: boolean) => void) | null>(null);
  // Opened over another, it's the same glass on the same glass: it takes a surface of its own (see
  // [data-over]), marked before its glass is first drawn.
  useLayoutEffect(() => {
    // The dialog's own ref isn't set until after this.
    const root = cardRef.current!.closest("dialog")!;
    if (!ahead && !root.open) root.toggleAttribute("data-over", root.ownerDocument.querySelector("dialog.lg-dialog[open]") != null);
  }, []);
  useRefraction(cardRef);

  useEffect(() => {
    const root = dialog.current!;
    const card = cardRef.current!;
    const scrim = scrimRef.current!;
    if (!ahead && !root.open) root.showModal();
    let leaving = false;
    let gone = false;

    // As a macOS alert, it swells into place as it comes into view, and
    // shrinks away quicker than it came.
    const spring = createSpring(0, 520, 42, (value) => {
      const t = Math.min(1, Math.max(0, value));
      card.style.opacity = String(Math.min(1, t / 0.6));
      card.style.transform = value === 1 ? "" : `scale(${0.92 + 0.08 * value})`;
      scrim.style.opacity = String(t);
      // Gone once it can't be made out, not when the spring has crept its
      // last fraction: the page is held until then.
      if (leaving && value < 0.02 && !gone) {
        gone = true;
        if (root.open) root.close();
        latest.current.left();
      }
    });

    if (ahead) {
      const show = hide(root);
      let step = 0;
      let frame = requestAnimationFrame(function next() {
        if (step === AHEAD) return latest.current.drawn();
        spring.set(++step / AHEAD, true);
        frame = requestAnimationFrame(next);
      });
      return () => {
        cancelAnimationFrame(frame);
        spring.stop();
        show();
      };
    }

    const release = lock();
    shown.current = (now) => {
      leaving = !now;
      if (leaving) spring.tune(900, 60);
      else spring.tune(520, 42);
      spring.set(now ? 1 : 0);
    };
    spring.paint();
    shown.current(latest.current.open);

    const cancel = (event: Event) => {
      event.preventDefault();
      if (latest.current.dismissible && latest.current.open) latest.current.ask(false);
    };
    // Closed some other way, as by a second Escape, it says so. The event
    // comes late: by then the dialog may be showing again.
    const shut = () => {
      if (gone || root.open) return;
      gone = true;
      if (latest.current.open) latest.current.ask(false);
      latest.current.left();
    };
    // Asked once: not again by a second press or key while it's on its way out.
    const outside = () => latest.current.dismissible && latest.current.open && latest.current.ask(false);
    root.addEventListener("cancel", cancel);
    root.addEventListener("close", shut);
    scrim.addEventListener("click", outside);

    return () => {
      shown.current = null;
      gone = true;
      spring.stop();
      root.removeEventListener("cancel", cancel);
      root.removeEventListener("close", shut);
      scrim.removeEventListener("click", outside);
      release();
      if (root.open) root.close();
    };
  }, [dialog, latest, ahead]);

  useEffect(() => shown.current?.(open), [open]);

  return (
    <>
      <div ref={scrimRef} className="lg-dialog-scrim" />
      <div ref={cardRef} className={cx("lg-glass lg-dialog-card", className)}>
        {children}
      </div>
    </>
  );
}

/**
 * A card of glass in the middle of the window that asks or says one thing,
 * as a macOS alert does, and holds the page until it's answered.
 */
export const Dialog: ForwardRefExoticComponent<DialogProps & RefAttributes<HTMLDialogElement>> = /* @__PURE__ */ forwardRef<
  HTMLDialogElement,
  DialogProps
>(function Dialog(
  { open: controlled, defaultOpen = false, onOpenChange, title, description, actions, dismissible = true, children, className, ...props },
  forwardedRef,
) {
  const ref = useRef<HTMLDialogElement>(null);
  useImperativeHandle(forwardedRef, () => ref.current!);
  const id = useId();
  const [own, setOwn] = useState(defaultOpen);
  const open = controlled ?? own;
  // In the page from when it opens until it has shrunk away.
  const [shown, setShown] = useState(open);
  if (open && !shown) setShown(true);
  const [ahead, drawn] = useAhead(ref, shown, "dialog");

  const latest = useRef<Latest>(null!);
  latest.current = {
    open,
    dismissible,
    ask(next) {
      if (controlled === undefined) setOwn(next);
      onOpenChange?.(next);
    },
    left: () => setShown(false),
    drawn,
  };

  return (
    <dialog
      ref={ref}
      role={dismissible ? undefined : "alertdialog"}
      aria-labelledby={title == null ? undefined : `${id}-title`}
      aria-describedby={description == null ? undefined : `${id}-description`}
      className={cx("lg-dialog", className)}
      {...props}
    >
      {ahead && <Card key="ahead" dialog={ref} latest={latest} ahead open={false} children={null} />}
      {shown && (
        <Card key="shown" dialog={ref} latest={latest} ahead={false} open={open}>
          {title != null && (
            <h2 id={`${id}-title`} className="lg-dialog-title">
              {title}
            </h2>
          )}
          {description != null && (
            <p id={`${id}-description`} className="lg-dialog-description">
              {description}
            </p>
          )}
          {children}
          {actions != null && <div className="lg-dialog-actions">{actions}</div>}
        </Card>
      )}
    </dialog>
  );
});
