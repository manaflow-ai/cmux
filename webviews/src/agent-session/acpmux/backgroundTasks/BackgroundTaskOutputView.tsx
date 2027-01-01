// Dedicated Background Task Output view inside BackgroundTasksPanel: clean command bar with
// syntax highlighting and copy action, status + elapsed badge in the panel header, and live
// line-numbered monospace output that follows new lines while running unless the reader scrolled up.
import { useEffect, useLayoutEffect, useMemo, useRef, useState, type CSSProperties } from "react";
import { Button } from "../../../ui/Button";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { useLiveBackgroundTaskOutput } from "../conversation/backgroundTaskOutput";
import { copyTextResult } from "../conversation/clipboard";
import { COPIED_MS } from "../conversation/copyButtonModel";
import { Check, Copy, TerminalSquare } from "../conversation/icons";
import { SHELL_ROLE_COLOR, shellTokens } from "../conversation/shellHighlight";
import { stripAnsi } from "../conversation/toolOutputModel";
import { useT } from "../i18n";
import type { BackgroundTask } from "./backgroundTasks";
import { splitOutputLines } from "./backgroundTaskOutputModel";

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

async function runCopyText(text: string): Promise<boolean> {
  try {
    return await copyTextResult(text);
  } catch {
    return false;
  }
}

function scheduleVisibleCopyReset(ms: number, onDone: () => void): () => void {
  const start = Date.now();
  const dueAt = start + ms;
  let timer: number | undefined;
  let done = false;
  let unsubscribe = () => {};
  const clear = () => {
    if (timer !== undefined) {
      window.clearTimeout(timer);
      timer = undefined;
    }
  };
  const finish = () => {
    if (done) return;
    done = true;
    clear();
    unsubscribe();
    onDone();
  };
  const arm = (now: number) => {
    if (done || timer !== undefined) return;
    const left = dueAt - now;
    if (left <= 0) {
      finish();
      return;
    }
    // timeout: reset Copied badge on background task output; hibernates while hidden.
    timer = window.setTimeout(() => {
      timer = undefined;
      finish();
    }, left);
  };
  if (!isPageHidden()) arm(start);
  if (!done) {
    unsubscribe = onPageVisibilityChange((hidden) => {
      if (done) return;
      if (hidden) clear();
      else arm(Date.now());
    });
  }
  return () => {
    done = true;
    clear();
    unsubscribe();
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
  const [prevTaskIdState, setPrevTaskIdState] = useState(task.id);
  if (prevTaskIdState !== task.id) {
    setPrevTaskIdState(task.id);
    setCopiedCmd(false);
    setCopiedOut(false);
  }
  const cmdCleanup = useRef<(() => void) | undefined>(undefined);
  const outCleanup = useRef<(() => void) | undefined>(undefined);
  const mounted = useRef(true);
  const cmdRequest = useRef(0);
  const outRequest = useRef(0);
  const prevTaskId = useRef(task.id);
  const scroller = useRef<HTMLDivElement>(null);
  const stickBottom = useRef(true);
  const pendingScrollCleanup = useRef<(() => void) | undefined>(undefined);
  const clearPendingScroll = () => {
    pendingScrollCleanup.current?.();
    pendingScrollCleanup.current = undefined;
  };
  useEffect(() => {
    mounted.current = true;
    return () => {
      mounted.current = false;
      cmdRequest.current += 1;
      outRequest.current += 1;
      cmdCleanup.current?.();
      outCleanup.current?.();
      cmdCleanup.current = undefined;
      outCleanup.current = undefined;
      pendingScrollCleanup.current?.();
      pendingScrollCleanup.current = undefined;
    };
  }, []);
  useLayoutEffect(() => {
    if (prevTaskId.current === task.id) return;
    prevTaskId.current = task.id;
    cmdRequest.current += 1;
    outRequest.current += 1;
    cmdCleanup.current?.();
    outCleanup.current?.();
    cmdCleanup.current = undefined;
    outCleanup.current = undefined;
    stickBottom.current = true;
    pendingScrollCleanup.current?.();
    pendingScrollCleanup.current = undefined;
  }, [task.id]);

  useLayoutEffect(() => {
    const el = scroller.current;
    if (!el || !running || !stickBottom.current) return;
    const doc = el.ownerDocument;
    if (isPageHidden(doc)) {
      if (!pendingScrollCleanup.current) {
        const stop = onPageVisibilityChange((hidden) => {
          if (hidden) return;
          pendingScrollCleanup.current = undefined;
          stop();
          const node = scroller.current;
          if (node?.isConnected && stickBottom.current) node.scrollTop = node.scrollHeight;
        }, doc);
        pendingScrollCleanup.current = stop;
      }
      return;
    }
    clearPendingScroll();
    el.scrollTop = el.scrollHeight;
  }, [plainOutput, running, task.id]);

  const onScroll = () => {
    const el = scroller.current;
    if (!el || isPageHidden(el.ownerDocument)) return;
    stickBottom.current = el.scrollHeight - el.scrollTop - el.clientHeight <= BOTTOM_STICKY_PX;
    if (!stickBottom.current) clearPendingScroll();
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
              const id = ++cmdRequest.current;
              const ok = await runCopyText(commandText);
              if (!mounted.current || cmdRequest.current !== id) return;
              cmdCleanup.current?.();
              cmdCleanup.current = undefined;
              setCopiedCmd(ok);
              if (ok) {
                const cleanup = scheduleVisibleCopyReset(COPIED_MS, () => {
                  if (mounted.current && cmdCleanup.current === cleanup) {
                    cmdCleanup.current = undefined;
                    setCopiedCmd(false);
                  }
                });
                cmdCleanup.current = cleanup;
              }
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
                const id = ++outRequest.current;
                const ok = await runCopyText(plainOutput);
                if (!mounted.current || outRequest.current !== id) return;
                outCleanup.current?.();
                outCleanup.current = undefined;
                setCopiedOut(ok);
                if (ok) {
                  const cleanup = scheduleVisibleCopyReset(COPIED_MS, () => {
                    if (mounted.current && outCleanup.current === cleanup) {
                      outCleanup.current = undefined;
                      setCopiedOut(false);
                    }
                  });
                  outCleanup.current = cleanup;
                }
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
