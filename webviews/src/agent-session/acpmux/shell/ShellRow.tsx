// A shell mode command's block in the transcript: the command, its status in one fixed slot
// (Stop while it runs, then its exit status and time), the end of its output (all of it once
// opened), and "Open in terminal", which types the command into a new terminal tab in the same
// folder without running it.
import { useContext } from "react";
import { KeyHint } from "../../../ui/KeyHint";
import { useT } from "../i18n";
import type { AcpmuxRow } from "../model";
import { Check, Spinner } from "../conversation/icons";
import { SHELL_COLLAPSED_LINES, ShellActionsContext } from "./shellRowModel";
function shellOutputView(raw: string, expanded: boolean): { text: string; hasOutput: boolean; long: boolean } {
  const output = raw.endsWith("\n") ? raw.slice(0, -1) : raw;
  if (!output) return { text: "", hasOutput: false, long: false };
  let pos = output.length;
  for (let seen = 0; seen < SHELL_COLLAPSED_LINES; seen += 1) {
    if (pos === 0) return { text: output, hasOutput: true, long: false };
    const nl = output.lastIndexOf("\n", pos - 1);
    if (nl < 0) return { text: output, hasOutput: true, long: false };
    pos = nl;
  }
  return { text: expanded ? output : output.slice(pos + 1), hasOutput: true, long: true };
}

export function ShellRow({
  row,
  expanded,
  onToggleActivity,
}: {
  row: AcpmuxRow;
  expanded: boolean;
  onToggleActivity: (id: string) => void;
}) {
  const t = useT();
  const actions = useContext(ShellActionsContext);
  const run = row.shell;
  if (!run) return null;
  const { text: shownText, hasOutput, long } = shellOutputView(run.output, expanded);
  const seconds = run.endedAt !== undefined ? (run.endedAt - run.startedAt) / 1000 : undefined;
  const time = seconds === undefined ? "" : seconds < 10 ? `${seconds.toFixed(1)}s` : `${Math.round(seconds)}s`;
  return (
    <div className="acpmux-shell-block" data-status={run.status}>
      <div className="acpmux-shell-block-head">
        <span className="acpmux-shell-block-glyph" aria-hidden="true">
          !
        </span>
        <code className="acpmux-shell-block-command">{run.command}</code>
        <span className="acpmux-shell-block-status">
          {run.status === "running" ? (
            actions ? (
              <button type="button" className="acpmux-shell-block-stop" onClick={() => actions.stop(run.id)}>
                <Spinner size={12} />
                {t("shell.stop")}
                <KeyHint keys="⌃C" />
              </button>
            ) : (
              <Spinner size={12} />
            )
          ) : (
            <>
              {run.status === "done" ? (
                <span className="acpmux-shell-block-ok">
                  <Check size={14} />
                  <span className="visually-hidden">{t("shell.succeeded")}</span>
                </span>
              ) : (
                <span className="acpmux-shell-block-failed">
                  {run.status === "stopped"
                    ? t("shell.stopped")
                    : run.exitCode !== undefined
                      ? t("shell.exit", { code: run.exitCode })
                      : t("shell.failed")}
                </span>
              )}
              {time && <span className="acpmux-shell-block-time">{time}</span>}
            </>
          )}
        </span>
        {/* No actions (a read-only transcript, conversation/GuestActionsBoundary.tsx): no Stop, no Open. */}
        {actions && (
          <button type="button" className="acpmux-shell-block-open" onClick={() => actions.openInTerminal(run)}>
            {t("shell.openInTerminal")}
          </button>
        )}
      </div>
      {(hasOutput || run.error) && (
        <pre className="acpmux-shell-block-output selectable">
          {(run.truncated || (long && !expanded)) && (
            <span className="acpmux-shell-block-cut" aria-hidden="true">
              …
            </span>
          )}
          {shownText}
          {run.error && <span className="acpmux-shell-block-error">{run.error}</span>}
        </pre>
      )}
      {long && (
        <button
          type="button"
          className="acpmux-shell-block-more"
          aria-expanded={expanded}
          onClick={() => onToggleActivity(row.id)}
        >
          {expanded ? t("shell.showLess") : t("shell.showAll")}
        </button>
      )}
    </div>
  );
}
