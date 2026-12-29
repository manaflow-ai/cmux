// A background shell's end in the transcript (cx-ncc.84, Claude parity), when the call that started
// it is not in the transcript (a page not loaded): a shell whose call is there ends on that call's
// own row instead (BackgroundMark.tsx, direct.ts markBackgroundCall). The collapsed note names
// the work and how it ended. Its details contain the command as typed.
//
// A click opens it in place, as a command row opens (CommandRow.tsx): the turn's fold motion and
// rotating chevron, the clicked line held where it is (foldAnchor.ts), and under it the Shell card
// with the whole command, the end of what it printed and its exit code when acpmux knows them
// (backgroundTaskOutput.ts), then the harness's own words on its end and Open in terminal. A click
// never opens anything else (Leo 2026-10-21: it replaced the window with an empty terminal); only
// Open in terminal opens the task's terminal beside the chat (background-task-terminal-DESIGN.md).
//
// It opens in one step, to its final card (Leo, 2026-11-09: "slow and bad loading state here :(").
// A note opened before its read answers (the click's hold ran out, or it was left open) draws that
// same card, its output box held at full size with a placeholder until the output comes.
// The output lives in acpmux's registry, so the note reads it ahead: once it has been drawn a
// moment, and at once on hover, focus or press. A click before that read answers keeps the note
// closed until it does (at most OPEN_HOLD_MS), then opens it whole; it never draws a stub that a
// card replaces later, pushing the rows under it twice.
import {
  useContext,
  useEffect,
  useId,
  useRef,
  useLayoutEffect,
  useState,
  type KeyboardEvent,
  type MouseEvent,
} from "react";
import { useT } from "../i18n";
import type { AcpmuxBackgroundTask } from "../model";
import { openProcessTerminal } from "../processTerminal";
import { useBackgroundTaskOutput } from "./backgroundTaskOutput";
import { useAnchoredCollapse } from "./useAnchoredCollapse";
import { TerminalSquare } from "./icons";
import { ShellBlock } from "./ShellBlock";
import { useTranscriptDisclosure } from "./transcriptDisclosureModel";
import { useTranscriptReadOnly } from "./readOnly";
import { SubagentNavContext } from "../subagents/subagentGroupModel";
import { commandSummary } from "./commandActions";
import { currentCommandRules } from "../session-info/commandLabelSettings";
import { spanDuration } from "./turns";
import { DisclosureChevron } from "./DisclosureChevron";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";

/// The longest a click waits for the registry before the note opens with what it has.
export const OPEN_HOLD_MS = 1500;

class ReservedRoomHolder {
  value = false;

  commit(next: boolean): void {
    this.value = next;
  }
}

export function BackgroundTaskNote({ task }: { task: AcpmuxBackgroundTask }) {
  const t = useT();
  // Read only, the owner's terminal is not the reader's to open.
  const readOnly = useTranscriptReadOnly();
  const openSubagent = useContext(SubagentNavContext);
  const { state, reason } = task;
  const [open, setOpen] = useTranscriptDisclosure(`bgtask:${task.toolCallId}`);
  const fold = useAnchoredCollapse({ open, onOpenChange: setOpen });
  const { headerRef } = fold;
  const detailsId = useId();
  const { output: read, settled, request } = useBackgroundTaskOutput(task.toolCallId, true);
  // A click waiting on the read: its stop. A second click while it waits takes it back.
  const holding = useRef<(() => void) | undefined>(undefined);
  useEffect(() => () => holding.current?.(), []);
  const onToggle = (event: MouseEvent) => {
    // A drag or a selection on the line is not a click (deliberateClick), held or not.
    if (!fold.deliberate(event)) return;
    if (holding.current) {
      holding.current();
      return;
    }
    const reading = open || settled ? undefined : request();
    if (!reading) {
      fold.toggle();
      return;
    }
    const startNow = Date.now();
    const dueAt = startNow + OPEN_HOLD_MS;
    let timer: ReturnType<typeof setTimeout> | undefined;
    let stopped = false;
    const clearTimer = () => {
      if (timer !== undefined) clearTimeout(timer);
      timer = undefined;
    };
    let unsubscribe: () => void = () => {};
    const stop = () => {
      if (stopped) return;
      stopped = true;
      clearTimer();
      unsubscribe();
      if (holding.current === stop) holding.current = undefined;
    };
    const go = () => {
      if (stopped || holding.current !== stop) return;
      stop();
      fold.setOpen(true);
    };
    const arm = (now: number) => {
      if (stopped || isPageHidden()) return;
      clearTimer();
      const remaining = Math.max(0, dueAt - now);
      // timeout: hold background task note closed briefly while waiting for registry output
      timer = setTimeout(() => {
        timer = undefined;
        if (stopped) return;
        const nowAt = Date.now();
        if (dueAt - nowAt > 0) {
          arm(nowAt);
          return;
        }
        go();
      }, remaining);
    };
    holding.current = stop;
    unsubscribe = onPageVisibilityChange((hidden) => {
      if (stopped) return;
      if (hidden) clearTimer();
      else arm(Date.now());
    });
    arm(startNow);
    void reading.then(go);
  };
  const named = task.description?.trim() || commandSummary(t, task.command, currentCommandRules());
  // The event's exit code (Codex sends one), else the registry's.
  const exitCode = task.exitCode ?? read.exitCode;
  // What the harness said of its end beyond the row's words: Claude Code's summary, else a reason the
  // row does not already name (it names a stop's).
  const detail = task.summary || reason;
  const owner = task.ownerTitle?.trim();
  const duration =
    task.startedAt !== undefined && task.endedAt !== undefined
      ? spanDuration(t, task.endedAt - task.startedAt)
      : undefined;
  const ownerLink = owner && task.ownerId && openSubagent;
  const ownerProps = ownerLink
    ? {
        role: "link" as const,
        tabIndex: 0,
        "data-deeplink": `#subagent:${task.ownerId}`,
        onClick: (event: MouseEvent) => {
          event.stopPropagation();
          openSubagent(task.ownerId!);
        },
        onKeyDown: (event: KeyboardEvent) => {
          if (
            event.defaultPrevented ||
            event.nativeEvent.isComposing ||
            event.keyCode === 229 ||
            event.metaKey ||
            event.ctrlKey ||
            event.altKey ||
            event.shiftKey
          ) {
            return;
          }
          if (event.key === "Enter" || event.key === " ") {
            event.preventDefault();
            event.stopPropagation();
            openSubagent(task.ownerId!);
          }
        },
      }
    : {};
  const hasOutput = Boolean(read.output?.trim());
  // Drawn open before its read answered: the card keeps the room it drew for the output (an eight-line
  // box, the exit code's line of a failed task) for as long as it stays open, so what lands fills that
  // room instead of growing or shrinking the card. Closed, it lets go.
  const pending = fold.present && !hasOutput && !settled;
  const [reservedHolder] = useState(() => new ReservedRoomHolder());
  const reserved = fold.present ? reservedHolder.value || pending : false;
  useLayoutEffect(() => {
    reservedHolder.commit(reserved);
  }, [reservedHolder, reserved]);
  // The placeholder shows only while no answer has come. A read that failed or found the task still
  // running is not final either, but its re-reads are bounded (BACKGROUND_REREAD_LIMIT), so bars there
  // could pulse forever: the reserved box stays, empty, and a later answer still lands in it.
  const waiting = pending && !read.unread && !read.running;
  return (
    <div className="cv-tools">
      <button
        type="button"
        className="cv-tool cv-bgtask is-toggle"
        data-state={state}
        aria-expanded={open}
        aria-controls={open ? detailsId : undefined}
        ref={headerRef}
        onClick={onToggle}
        onPointerEnter={request}
        onPointerDown={request}
        onFocus={request}
      >
        <span className="cv-tool__icon">
          <TerminalSquare />
        </span>
        <span className="cv-tool__text cv-bgtask__text">
          {owner && (
            <>
              <span className="cv-bgtask__owner" {...ownerProps}>
                {owner}
              </span>{" "}
            </>
          )}
          {named ? (
            <span className="cv-bgtask__title">{named}</span>
          ) : (
            task.command && <code className="cv-bgtask__command">{task.command}</code>
          )}
          <span className="cv-bgtask__state">
            {(named || task.command) && " · "}
            {t(`bgTask.state.${state}`)}
          </span>
        </span>
        <DisclosureChevron open={open} />
      </button>
      {fold.present && (
        <div {...fold.bodyProps}>
          {/* One card from the first frame, output or not (Leo, 2026-12-09, on a note that opened to a
              loose column of words and then reflowed into this card: "what the hell loading happened
              here"): before the registry's read answers, its output box stands at the size a long
              output fills and holds a quiet placeholder, and the harness's words already sit in the
              card's last line, so the output landing moves nothing. */}
          <ShellBlock
            id={detailsId}
            command={task.command}
            output={hasOutput ? read.output!.replace(/\n$/, "") : undefined}
            cut={read.cut}
            exitCode={exitCode}
            took={duration}
            pending={waiting}
            reserve={reserved}
            holdExit={reserved && state === "failed"}
            footer={
              (detail || (task.toolCallId && !readOnly)) && (
                <div className="cv-bgtask__foot">
                  {detail && <span className="cv-bgtask__detail">{detail}</span>}
                  {task.toolCallId && !readOnly && (
                    <button
                      type="button"
                      className="cv-bgtask__open"
                      onClick={() => void openProcessTerminal(task.toolCallId)}
                    >
                      <TerminalSquare />
                      {t("shell.openInTerminal")}
                    </button>
                  )}
                </div>
              )
            }
          />
        </div>
      )}
    </div>
  );
}
