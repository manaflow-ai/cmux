// Attachment View (`agentPane.attachmentView`, composerSettings.ts) lives in Settings > Chats
// rather than the composer or sent-prompt right-click menus.
import type { ContextMenuItem } from "../../../ui/ContextMenu";
import { type AttachmentView, setAttachmentView } from "../composerSettings";
import type { Translate } from "../i18n";

export function attachmentViewMenu(
  _view: AttachmentView,
  _t: Translate,
  _pick: (next: AttachmentView) => void = setAttachmentView,
): ContextMenuItem[] {
  return [];
}
