// Lawrence, 2026-12-06: "if i drag a file or image in to a chat gui input area, it must immediately
// focus the chat input gui area". A drop a composer takes (attachmentIntakeModel.ts) puts the
// keyboard in its message box, as Home's message box does after a drop (MessagesLab
// PaneHost+DropFocus.swift): the caret goes to the end of the text, which stays as typed. A box that
// already has the keyboard keeps the person's caret, so an inline attachment lands where they put it.
// The host makes the drop's pane the focused one (AgentPaneView `onDropFocus`).
import { focusRoute } from "../../../ui/focusRoute";

/// What the intake needs of a message box (MarkdownField's handle).
export type DropFocusField = {
  element(): HTMLElement | null;
  focus(): void;
  /// Past the text's length: the end.
  setCaret(offset: number): void;
};

/// Puts the keyboard in `field` for a drop it took. False when there is no box to focus.
export function focusFieldForDrop(field: DropFocusField | null | undefined): boolean {
  const element = field?.element();
  if (!field || !element) return false;
  const active = element.ownerDocument.activeElement;
  if (active && element.contains(active)) return true;
  // A drop is the person's own gesture: never refused as a move away from their typing.
  if (!focusRoute(field, "person", "a file dropped on the chat: its message box")) return false;
  field.setCaret(Number.MAX_SAFE_INTEGER);
  return true;
}
