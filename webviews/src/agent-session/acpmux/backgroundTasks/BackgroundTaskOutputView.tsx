// Dedicated Background Task Output view inside BackgroundTasksPanel: clean command bar with
// syntax highlighting and copy action, status + elapsed badge in the panel header, and live
// line-numbered monospace output that follows new lines while running unless the reader scrolled up.
import { useEffect, useLayoutEffect, useMemo, useRef, useState, type CSSProperties } from "react";
import { Button } from "../../../ui/Button";
import { useLiveBackgroundTaskOutput } from "../conversation/backgroundTaskOutput";
import { copyTextResult } from "../conversation/clipboard";
import { COPIED_MS } from "../conversation/copyButtonModel";
import { Check, Copy, TerminalSquare } from "../conversation/icons";
import { SHELL_ROLE_COLOR, shellTokens } from "../conversation/shellHighlight";
import { stripAnsi } from "../conversation/toolOutputModel";
import { useT } from "../i18n";
import type { BackgroundTask } from "./backgroundTasks";

/// Cap mounted output lines so even multi-megabyte logs stay responsive in O(1) DOM cost.
const MAX_MOUNTED_OUTPUT_LINES = 1_500;
const BOTTOM_STICKY_PX = 24;

function HighlightedCommand({ command }: { command: string }) {
  const tokens = useMemo(() => shellTokens(command), [command]);
  return (
    <code className="acpmux-bg-output__cmd-text cv-shell__command">
      {tokens.map((token, index) =>
        token.role ? (
          // visible-only-ok: tokenized single command string (bounded by MAX_HIGHLIGHTED_COMMAND)
          <span key={index} style={{ color: SHELL_ROLE_COLOR[token.role] }}>
            {token.text}
          </span>
        ) : (
          token.text
        ),
      )}
    </code>
  );
}

/// Splits stripped command output into display lines, keeping the true 1-based starting line number
/// when a very large output is windowed to its newest `MAX_MOUNTED_OUTPUT_LINES` lines.
export function splitOutputLines(output: string): { startLine: number; lines: string[]; omittedLines: number } {
  if (!output) return { startLine: 1, lines: [], omittedLines: 0 };
  const normalized = output.replace(/\r\n/g, "\n").replace(/\n$/, "");
  if (normalized.length === 0) return { startLine: 1, lines: [], omittedLines: 0 };
  const all = normalized.split("\n");
  if (all.length <= MAX_MOUNTED_OUTPUT_LINES) return { startLine: 1, lines: all, omittedLines: 0 };
  const omittedLines = all.length - MAX_MOUNTED_OUTPUT_LINES;
  return {
    startLine: omittedLines + 1,
    lines: all.slice(omittedLines),
    omittedLines,
  };
}

export function BackgroundTaskOutputView({
  task,
  readsOutput = true,
  onOpenTerminal,
}: {
  task: BackgroundTask;
  readsOutput?: boolean;
  onOpenTerminal?: () => void;
}) {
  const t = useT();
  const read = useLiveBackgroundTaskOutput(task.toolCallId, task.processId, readsOutput);
  const rawOutput = readsOutput ? read.output : undefined;
  const plainOutput = useMemo(() => (rawOutput ? stripAnsi(rawOutput) : ""), [rawOutput]);
  const { startLine, lines: visibleLines, omittedLines } = useMemo(() => splitOutputLines(plainOutput), [plainOutput]);
  const commandText = task.command ?? task.title;
  const running = task.state === "running";
  const failedExit = !running && read.exitCode !== undefined && read.exitCode !== 0 ? read.exitCode : undefined;

  const [copiedCmd, setCopiedCmd] = useState(false);
  const [copiedOut, setCopiedOut] = useState(false);
  const cmdTimer = useRef<number | undefined>(undefined);
  const outTimer = useRef<number | undefined>(undefined);
  useEffect(
    () => () => {
      window.clearTimeout(cmdTimer.current);
      window.clearTimeout(outTimer.current);
    },
    [],
  );

  const scroller = useRef<HTMLDivElement>(null);
  const stickBottom = useRef(true);

  useLayoutEffect(() => {
    const el = scroller.current;
    if (!el || !running || !stickBottom.current) return;
    el.scrollTop = el.scrollHeight;
  }, [plainOutput, running]);

  const onScroll = () => {
    const el = scroller.current;
    if (!el) return;
    stickBottom.current = el.scrollHeight - el.scrollTop - el.clientHeight <= BOTTOM_STICKY_PX;
  };

  const digits = Math.max(2, String(startLine + visibleLines.length).length);

  return (
    <div className="acpmux-bg-output" data-task-id={task.id} data-state={task.state} data-focused="true">
      <div className="acpmux-bg-output__command">
        <HighlightedCommand command={commandText} />
        <div className="acpmux-bg-output__cmd-actions">
          <Button
            variant="ghost"
            type="button"
            size="sm"
            icon
            className="acpmux-bg__icon acpmux-bg-output__copy"
            aria-label={t(copiedCmd ? "code.copied" : "code.copy")}
            title={t(copiedCmd ? "code.copied" : "code.copy")}
            data-copied={copiedCmd || undefined}
            onClick={async () => {
              const ok = await copyTextResult(commandText);
              window.clearTimeout(cmdTimer.current);
              setCopiedCmd(ok);
              if (ok) cmdTimer.current = window.setTimeout(() => setCopiedCmd(false), COPIED_MS);
            }}
          >
            {copiedCmd ? <Check size={14} /> : <Copy size={14} />}
          </Button>
          {plainOutput.length > 0 && (
            <Button
              variant="ghost"
              type="button"
              size="sm"
              className="acpmux-bg__command-action"
              data-copied={copiedOut || undefined}
              onClick={async () => {
                const ok = await copyTextResult(plainOutput);
                window.clearTimeout(outTimer.current);
                setCopiedOut(ok);
                if (ok) outTimer.current = window.setTimeout(() => setCopiedOut(false), COPIED_MS);
              }}
            >
              {copiedOut ? <Check size={12} /> : <Copy size={12} />}
              {t(copiedOut ? "code.copied" : "tools.detail.copyOutput")}
            </Button>
          )}
          {onOpenTerminal && (
            <Button
              variant="ghost"
              type="button"
              size="sm"
              className="acpmux-bg__command-action"
              onClick={onOpenTerminal}
            >
              <TerminalSquare size={12} />
              {t("shell.openInTerminal")}
            </Button>
          )}
        </div>
      </div>
      <div ref={scroller} className="acpmux-bg-output__scroll" onScroll={onScroll}>
        {(read.cut || omittedLines > 0) && (
          <div className="acpmux-bg-output__cut" aria-hidden="true">
            …
          </div>
        )}
        {visibleLines.length > 0 && (
          <div
            className="acpmux-bg-output__lines cv-shell__output"
            style={{ "--acpmux-bg-ln-ch": `${digits}ch` } as CSSProperties}
          >
            {visibleLines.map((line, index) => (
              <div className="acpmux-bg-output__line" key={startLine + index}>
                <span className="acpmux-bg-output__ln" aria-hidden="true">
                  {startLine + index}
                </span>
                <span className="acpmux-bg-output__text">{line.length > 0 ? line : "\u00a0"}</span>
              </div>
            ))}
          </div>
        )}
        {failedExit !== undefined && (
          <div className="acpmux-bg-output__exit acpmux-bg__failed">{t("shell.exit", { code: failedExit })}</div>
        )}
      </div>
    </div>
  );
}
