import { memo, useRef } from "react";
import { Dialog } from "../../../ui/Dialog";
import { DialogButton } from "../../../ui/DialogButton";

/// The title menu's Delete confirmation, on the sheet role's glass (ui/popupSurface.css) with the
/// shared buttons (ui/controls.css): Close subtle, Delete the one solid danger button. It opens on its Delete button, so Return deletes as the
/// button's key hint says; Escape, an outside click and Close dismiss it (`onDismiss`).
function DeleteChatDialogView({
  open,
  onOpenChange,
  onDismiss,
  onConfirm,
  title,
  body,
  closeLabel,
}: {
  open: boolean;
  onOpenChange: (next: boolean) => void;
  onDismiss: () => void;
  onConfirm: () => void;
  title: string;
  body: string;
  closeLabel: string;
}) {
  const confirm = useRef<HTMLButtonElement | null>(null);
  return (
    <Dialog
      open={open}
      onOpenChange={onOpenChange}
      label={title}
      className="ui-glass ui-glass-floats acpmux-delete-dialog"
      initialFocus={confirm}
      onKeyDown={(event) => {
        if (
          event.nativeEvent.isComposing ||
          event.keyCode === 229 ||
          event.metaKey ||
          event.ctrlKey ||
          event.altKey ||
          event.shiftKey
        )
          return;
        if (event.key !== "Enter" || (event.target as HTMLElement).closest("button")) return;
        event.preventDefault();
        event.stopPropagation();
        onConfirm();
      }}
    >
      <h2>{title}</h2>
      <p>{body}</p>
      <div className="acpmux-delete-dialog-actions">
        <DialogButton
          dialogKey="escape"
          className="ui-button ui-btn"
          data-variant="subtle"
          data-size="md"
          onClick={onDismiss}
        >
          {closeLabel}
        </DialogButton>
        <DialogButton
          ref={confirm}
          dialogKey="return"
          className="ui-button ui-btn"
          data-variant="solid"
          data-size="md"
          data-danger=""
          onClick={onConfirm}
        >
          {title}
        </DialogButton>
      </div>
    </Dialog>
  );
}

/// Drawn again only when its props change: the pane renders on every streamed token and hands it
/// stable callbacks (pane/paneHeld.ts), so a token draws none of it.
export const DeleteChatDialog = memo(DeleteChatDialogView);
