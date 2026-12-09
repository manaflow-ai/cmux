// A modal dialog over Base UI Dialog: focus moves in and is trapped, the page behind is inert,
// Escape and a press outside dismiss it, and focus returns to where it was.
//
// A visible `DialogTitle` names the dialog and a `DialogDescription` describes it: Base UI links
// them to the popup as `aria-labelledby` and `aria-describedby`, so VoiceOver reads the title and
// the sentence a person sees. `alert` makes it an alert dialog (Base UI AlertDialog): role
// `alertdialog`, and a press outside does not dismiss it, so a confirm needs an answer.
import { useEffect, type CSSProperties, type KeyboardEvent as ReactKeyboardEvent, type ReactNode } from "react";
import { AlertDialog as BaseAlertDialog } from "@base-ui/react/alert-dialog";
import { Dialog as BaseDialog } from "@base-ui/react/dialog";
import { useExperimentArm } from "../experiments/useExperimentArm";
import { dialogCorner } from "./dialogCorner.experiment";
import { usePortalContainer } from "./UiProvider";
import { cx } from "./cx";

export interface DialogProps {
  open: boolean;
  /** Called with false on Escape (when the content did not handle it) and on a press outside. */
  onOpenChange(open: boolean): void;
  /** The accessible name when the dialog shows no `DialogTitle`; a title inside names it instead. */
  label?: string;
  /** An alert dialog: role `alertdialog`, and a press outside never dismisses it (Escape still does). */
  alert?: boolean;
  /** Keep the dialog open when the person presses the backdrop. */
  disablePointerDismissal?: boolean;
  className?: string;
  backdropClassName?: string;
  /** The popup's own style (a custom property it reads). */
  style?: CSSProperties;
  initialFocus?: React.ComponentProps<typeof BaseDialog.Popup>["initialFocus"];
  finalFocus?: React.ComponentProps<typeof BaseDialog.Popup>["finalFocus"];
  /** Keys of the dialog's own content. The popup takes focus when a press inside lands on no
   * focusable element, so a handler on an inner element would miss them. */
  onKeyDown?: (event: React.KeyboardEvent<HTMLElement>) => void;
  children: ReactNode;
}

function findPrimaryDialogButton(popup: HTMLElement): HTMLButtonElement | null {
  // The first marked button decides: a disabled one (busy) means Return presses nothing, never the next match.
  const marked =
    popup.querySelector<HTMLButtonElement>('button[aria-keyshortcuts="Enter"]') ??
    popup.querySelector<HTMLButtonElement>('button[type="submit"]') ??
    popup.querySelector<HTMLButtonElement>('button[data-role="default"]');
  return marked && !marked.disabled ? marked : null;
}

function targetOwnsReturn(target: EventTarget | null, popup: HTMLElement): boolean {
  if (!(target instanceof Element) || target === popup) return false;
  if ((target as HTMLElement).isContentEditable) return true;
  const tag = target.tagName.toLowerCase();
  if (tag === "textarea") return true;
  if (tag === "input" && ["button", "submit", "reset", "file"].includes((target as HTMLInputElement).type)) return true;
  return Boolean(
    target.closest(
      'button, a[href], [role="button"], [role="link"], [role="menu"], [role="menuitem"], [role="listbox"], [role="option"], [role="combobox"], [role="treeitem"], [role="tab"], [role="switch"], [role="checkbox"], [role="slider"], [role="radio"], select, [aria-haspopup][aria-expanded="true"]',
    ),
  );
}

function triggerButton(button: HTMLButtonElement): void {
  if (button.type === "submit" && button.form) {
    button.form.requestSubmit(button);
  } else {
    button.click();
  }
}

function handleDialogReturn(event: ReactKeyboardEvent<HTMLElement>): void {
  if (event.defaultPrevented || event.key !== "Enter" || event.repeat) return;
  if (event.nativeEvent.isComposing || event.keyCode === 229) return;
  const chordSubmit = (event.metaKey || event.ctrlKey) && !event.altKey && !event.shiftKey;
  const plainSubmit = !event.metaKey && !event.ctrlKey && !event.altKey && !event.shiftKey;
  if (!chordSubmit && !plainSubmit) return;

  const popup = event.currentTarget;
  const target = event.target;
  // React bubbles keys through portals: a nested popover's Return is not this dialog's.
  if (!(target instanceof Node) || !popup.contains(target)) return;
  if (!chordSubmit && targetOwnsReturn(target, popup)) return;

  if (target instanceof HTMLInputElement && target.form) {
    const formSubmit = target.form.querySelector<HTMLButtonElement>(
      'button[type="submit"]:not(:disabled), input[type="submit"]:not(:disabled)',
    );
    if (formSubmit) {
      if (plainSubmit && !["checkbox", "radio", "range", "color"].includes(target.type)) {
        // Native HTML form submission handles text/email/password/search/url/number inputs.
        return;
      }
      event.preventDefault();
      target.form.requestSubmit(formSubmit);
      return;
    }
  }

  if (target instanceof Element) {
    const ownForm = target.closest("form");
    const ownSubmit = ownForm?.querySelector<HTMLButtonElement>('button[type="submit"]:not(:disabled)');
    if (ownForm && ownSubmit) {
      event.preventDefault();
      ownForm.requestSubmit(ownSubmit);
      return;
    }
  }

  const primary = findPrimaryDialogButton(popup);
  if (!primary) return;
  event.preventDefault();
  triggerButton(primary);
}

export function Dialog({
  open,
  onOpenChange,
  label,
  alert = false,
  disablePointerDismissal = false,
  className,
  backdropClassName,
  style,
  initialFocus,
  finalFocus,
  onKeyDown,
  children,
}: DialogProps) {
  const container = usePortalContainer();
  // RFD 0207 "Dialog corner": the dialog-corner experiment's arm (off by default; popupSurface.css).
  const corner = useExperimentArm(dialogCorner);
  useEffect(() => {
    if (!open) return;
    const guardChordEscape = (event: KeyboardEvent) => {
      if (event.key !== "Escape" || !(event.metaKey || event.ctrlKey || event.altKey)) return;
      event.preventDefault();
      event.stopImmediatePropagation();
    };
    document.addEventListener("keydown", guardChordEscape, true);
    return () => document.removeEventListener("keydown", guardChordEscape, true);
  }, [open]);
  const Root = alert ? BaseAlertDialog.Root : BaseDialog.Root;
  const dismissal = alert ? {} : { disablePointerDismissal };
  // A dialog drawn as the shared glass (`.ui-dialog.ui-glass`, popupSurface.css THE SHEET ROLE) is the App's
  // sheet glass under the page in a see-through Chromium page (ui/glass/hostGlass.ts), as a native dialog
  // card is; the page under it blurs in place. One without `.ui-glass` draws no glass to hand over.
  const glass = /(?:^|\s)ui-glass(?:\s|$)/.test(className ?? "");
  return (
    <Root open={open} onOpenChange={(next) => onOpenChange(next)} {...dismissal}>
      <BaseDialog.Portal container={container}>
        <BaseDialog.Backdrop className={cx("ui-backdrop", backdropClassName)} />
        <BaseDialog.Popup
          className={cx("ui-dialog", className)}
          data-host-glass={glass ? "popover" : undefined}
          data-host-glass-role={glass ? "sheet" : undefined}
          data-host-glass-cover={glass ? "" : undefined}
          data-page-glass={glass ? undefined : "a dialog whose class draws no .ui-glass: no glass to hand to the App"}
          data-surface-role="sheet"
          data-dialog-corner={corner}
          aria-label={label}
          style={style}
          initialFocus={initialFocus}
          finalFocus={finalFocus}
          onKeyDown={(event) => {
            onKeyDown?.(event);
            handleDialogReturn(event);
          }}
          onKeyDownCapture={(event) => {
            // Cmd/Ctrl/Option chords belong to the host dispatcher, even while a dialog is open.
            if (event.key === "Escape" && (event.metaKey || event.ctrlKey || event.altKey)) {
              event.preventDefault();
              event.stopPropagation();
            }
          }}
        >
          {children}
        </BaseDialog.Popup>
      </BaseDialog.Portal>
    </Root>
  );
}

export interface DialogTitleProps {
  className?: string;
  children: ReactNode;
}

/** The dialog's visible heading, which names it (`aria-labelledby`). */
export function DialogTitle({ className, children }: DialogTitleProps) {
  return <BaseDialog.Title className={cx("ui-dialog-title", className)}>{children}</BaseDialog.Title>;
}

export interface DialogDescriptionProps {
  className?: string;
  children: ReactNode;
}

/** The dialog's visible sentence, which describes it (`aria-describedby`). */
export function DialogDescription({ className, children }: DialogDescriptionProps) {
  return <BaseDialog.Description className={cx("ui-dialog-description", className)}>{children}</BaseDialog.Description>;
}
