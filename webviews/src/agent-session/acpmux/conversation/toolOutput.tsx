// A tool call's output as the transcript shows it. Terminals colour their output and agents pass it
// on raw, so the escape codes come out ("[32m"); a call can also print a megabyte, which drawn
// whole stalls the pane. An opened call shows the output without colour codes, and only its end
// (where results and errors are) until the reader asks for all of it.

import { useT } from "../i18n";
import { ExpandRow } from "./ExpandRow";
import { useOutput } from "./toolOutputModel";
/// Show all output / Show less under an output long enough that only its end is drawn (its box
/// scrolls through that end; this draws the rest). The block's whole bottom row (ExpandRow.tsx).
export function OutputMore({
  output,
  long = output.long,
  open = output.all,
  onToggle = output.toggle,
}: {
  output: ReturnType<typeof useOutput>;
  /** A rendered result can overflow its viewport even when it fits the tail window. */
  long?: boolean;
  open?: boolean;
  onToggle?: () => void;
}) {
  const t = useT();
  if (!long) return null;
  return (
    <ExpandRow
      className="cv-output-more"
      open={open}
      onToggle={onToggle}
      label={open ? t("shell.showLess") : t("shell.showAll")}
    />
  );
}
