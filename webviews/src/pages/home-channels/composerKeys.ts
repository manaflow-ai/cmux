export type ComposerKeyAction = "cancel" | "edit-last" | undefined;

/** Determines whether a keydown in the channel composer triggers cancel (Escape) or edit-last (ArrowUp on empty). */
export function composerKeyAction(
  event: Pick<
    KeyboardEvent,
    "key" | "defaultPrevented" | "isComposing" | "metaKey" | "ctrlKey" | "altKey" | "shiftKey"
  > & { keyCode?: number },
  options: { canCancel: boolean; canEditLast: boolean; isEmpty: boolean },
): ComposerKeyAction {
  if (event.defaultPrevented || event.isComposing || event.keyCode === 229) return undefined;
  if (event.metaKey || event.ctrlKey || event.altKey) return undefined;
  if (event.key === "Escape" && !event.shiftKey && options.canCancel) return "cancel";
  if (event.key === "ArrowUp" && !event.shiftKey && options.canEditLast && options.isEmpty) return "edit-last";
  return undefined;
}
