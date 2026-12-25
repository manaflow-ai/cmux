import type { SchemaRow } from "./schema";
import { locale, text } from "./strings";
import { PHASE1_SUMMARIES } from "./phase1Overhaul";

/**
 * The row's one summary line: the set choice's own summary when it has one (it says what that choice
 * does: `sidebar.minimalMode` names the parts of the sidebar it hides), else the row's.
 */
export function rowSummary(row: SchemaRow, value: unknown, isEnglish = locale() === "en"): string | null {
  const choice = row.choices?.find((candidate) => candidate.value === value)?.summary;
  if (choice) return text(choice);
  return (isEnglish ? PHASE1_SUMMARIES[row.key] : undefined) ?? (row.summary ? text(row.summary) : null);
}
