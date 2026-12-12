import { useT } from "../i18n";
import "./SubagentEmptyRow.css";

/// A child with no rows to draw once its records are read: one line saying it has none. While its
/// pane reads them it has no row, and the transcript shows its loading mark (subagentOwnLog.ts). No
/// line explaining what would appear (Leo, 2026-11-27: "unnecesssary message and these take way too
/// long to load"). Never a working indicator for the agent itself.
export function SubagentEmptyRow() {
  const t = useT();
  return (
    <section className="cv-subagent-empty">
      <h3>{t("subagents.empty.title")}</h3>
    </section>
  );
}
