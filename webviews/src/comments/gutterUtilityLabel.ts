// Pierre's gutter "+" button (the diff viewer's only way to start a comment) ships as
// `<button data-utility-button>` holding just an icon, so VoiceOver, the accessibility
// tree, and the feature-flow walker saw a nameless button. Pierre reuses one button per
// file and moves it to the hovered line's number cell, so naming it on line enter keeps
// it named wherever it goes.
export function labelGutterUtilityButton(numberElement: Element | null | undefined, label: string): void {
  const button = numberElement?.querySelector("[data-utility-button]");
  if (button == null || button.getAttribute("aria-label") === label) {
    return;
  }
  button.setAttribute("aria-label", label);
}
