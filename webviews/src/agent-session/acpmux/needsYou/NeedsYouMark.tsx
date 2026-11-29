// The one mark that says "this needs you" (the Needs you pill and list, the composer hat's
// questions and tucked tab, the Chief dock, a started task, a started chat's status, a reply's
// needs-you link): the question card's own icon (`status.question`) in the muted ink, never a
// coloured dot. Sized to the icons beside it; styled in needsYou.css. `NeedsYouLabel` is the mark
// with its words, "Needs your input", as every card's header draws it.
import { Icon } from "../icons/Icon";
import { useT } from "../i18n";

/// The needs-you icon's catalog name, for a surface that draws it through its own icon slot.
export const NEEDS_YOU_ICON = "status.question";

export function NeedsYouMark({ size = 14, row, className }: { size?: number; row?: boolean; className?: string }) {
  return (
    <Icon
      name={NEEDS_YOU_ICON}
      size={size}
      row={row}
      className={className ? `acpmux-needs-you-mark ${className}` : "acpmux-needs-you-mark"}
    />
  );
}

/// The mark and "Needs your input": the question card's header and folded pill, the next-step card's
/// header. Its parent lays the two out (a flex row with its gap).
export function NeedsYouLabel() {
  const t = useT();
  return (
    <>
      <NeedsYouMark />
      {t("question.needsInput")}
    </>
  );
}
