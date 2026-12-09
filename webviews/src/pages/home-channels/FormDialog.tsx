// The frame of every sheet of the page (routes.ts): one dialog, one decision. The page behind dims
// (the shared popup rule); a large title and one muted sentence say what the dialog does; the
// fields follow; the actions sit bottom-right with the primary one last. ui/Dialog traps focus,
// returns it on close and closes on Escape or a press outside. Return submits from a field;
// Cmd-Return submits from a multi-line field too.
import { useRef, type FormEvent, type KeyboardEvent, type ReactNode } from "react";
import { Dialog } from "../../ui/Dialog";
import { KeyboardScope } from "../../ui/KeyboardScope";

export interface FormDialogProps {
  title: string;
  lead?: string;
  onClose(): void;
  /** Called on Return and on the primary button; not while `busy`. */
  onSubmit?(): void;
  /** The buttons, primary last. */
  actions: ReactNode;
  busy?: boolean;
  /** A wider dialog for the Chief profile (two-line fields). */
  wide?: boolean;
  children?: ReactNode;
}

export function FormDialog({ title, lead, onClose, onSubmit, actions, busy, wide, children }: FormDialogProps) {
  // The first field takes focus (else the primary submit action): the sheet's first decision.
  const formRef = useRef<HTMLFormElement | null>(null);
  const initialFocus = () =>
    formRef.current?.querySelector<HTMLElement>("input:not([type=file]), textarea") ??
    formRef.current?.querySelector<HTMLElement>('.lg-form-actions button[type="submit"]') ??
    formRef.current?.querySelector<HTMLElement>('.lg-form-actions button[aria-keyshortcuts="Enter"]') ??
    formRef.current?.querySelector<HTMLElement>(".lg-form-actions button") ??
    null;
  const submit = (event: FormEvent) => {
    event.preventDefault();
    if (!busy) onSubmit?.();
  };
  const keys = (event: KeyboardEvent<HTMLDivElement>) => {
    if (
      event.key === "Enter" &&
      (event.metaKey || event.ctrlKey) &&
      !event.altKey &&
      !event.shiftKey &&
      !event.nativeEvent.isComposing &&
      !busy
    ) {
      event.preventDefault();
      onSubmit?.();
    }
  };
  return (
    <Dialog
      open
      onOpenChange={(open) => {
        if (!open) onClose();
      }}
      label={title}
      className={`ui-glass ui-glass-floats lg-form${wide ? " wide" : ""}`}
      backdropClassName="lg-scrim"
      initialFocus={initialFocus}
    >
      <form
        ref={formRef}
        className="lg-form-frame"
        // The form says why a field is wrong in its own status line: the browser's validation bubble
        // (an email field's) would stop the submit before it, so it is off.
        noValidate
        onSubmit={submit}
        aria-busy={busy || undefined}
      >
        <KeyboardScope className="lg-form-keys" handleKeyDown={keys}>
          <header className="lg-form-head">
            <h2 className="lg-form-title">{title}</h2>
            {lead && <p className="lg-form-lead">{lead}</p>}
          </header>
          {children && <div className="lg-form-body">{children}</div>}
          <footer className="lg-form-actions">{actions}</footer>
        </KeyboardScope>
      </form>
    </Dialog>
  );
}
