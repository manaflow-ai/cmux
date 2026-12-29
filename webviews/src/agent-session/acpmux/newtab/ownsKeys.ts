/// A control that takes typed keys itself: a text field, or a menu or list with type-ahead.
export function ownsKeys(element: Element): boolean {
  if (
    (element as HTMLElement).isContentEditable ||
    element.closest('input, textarea, select, [contenteditable]:not([contenteditable="false"])')
  )
    return true;
  return (
    element.closest('[role="menu"], [role="listbox"], [role="dialog"], [role="alertdialog"], [role="combobox"]') !==
    null
  );
}
