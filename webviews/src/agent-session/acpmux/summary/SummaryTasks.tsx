// The summary card's Background tasks (SummaryBody.tsx), with Session Info off (Debug Settings
// `agent.sessionInfo`; on, Session Info's TasksSection.tsx lists them): the chat's background
// commands (session-info/processes.ts `backgroundCommands`), running ones first and newest first, each
// with its description, state, elapsed time and a Stop button (session-info/TasksSection.tsx
// `StopButton`). Finished work stays visible as compact cards so a completed or failed task does
// not disappear behind an aggregate count. Long lists remain in the card and can be opened in
// Session Info with the final row.
// A row opens the command's terminal beside the chat (processTerminal.ts). A command that starts
// while the card is drawn drops in at the top (ui/presence.ts `useArrivals`); the ones the card is
// drawn with are simply there.
import { useContext, useMemo } from "react";
import { useArrivals } from "../../../ui/presence";
import { useT } from "../i18n";
import { Icon } from "../icons/Icon";
import { rowIconSize } from "../icons/iconSize";
import { OpenBackgroundTasks } from "../backgroundTasks/openBackgroundTasks";
import { openProcessTerminal } from "../processTerminal";
import { arrivalKey, type BackgroundCommand, sendLabel, splitCommands, stopId } from "../session-info/processes";
import { StopButton } from "../session-info/TasksSection";
import { COMMAND_STATE } from "../session-info/tasksSectionModel";
import { RunningElapsed, SummaryTaskClock } from "./SummaryTaskClock";

const ROW_ICON = rowIconSize(12);
export function SummaryTasks({
  commands,
  onStop,
  onFollow,
  onOpenInPane,
}: {
  commands: readonly BackgroundCommand[];
  /// `_acpmux/process/kill`; without it, or for a command the registry does not list, no Stop.
  onStop?: (processId: string) => Promise<unknown>;
  /// Called when a row opens its terminal.
  onFollow?: () => void;
  /// Opens Session Info's complete Background tasks section beside the chat.
  onOpenInPane?: () => void;
}) {
  const t = useT();
  const openTasks = useContext(OpenBackgroundTasks);
  const { running, finished } = useMemo(() => splitCommands(commands), [commands]);
  const { arrived, played } = useArrivals(commands.map(arrivalKey), commands.map(arrivalKey));
  if (commands.length === 0) return null;
  const title = t("summary.backgroundTasks");
  const row = (command: BackgroundCommand) => {
    const live = command.state === "running";
    const toolCallId = command.toolCallId;
    const key = arrivalKey(command);
    const enters = live && arrived.has(key);
    const detail = command.description && command.description !== command.command ? command.description : undefined;
    // A background `acpmux send` names who it goes to, as Session Info's tasks and the tray do.
    const sent = sendLabel(t, command);
    return (
      // Keyed as it arrives, by the call that started it, so the registry listing it keeps the row.
      <li
        key={key}
        className="acpmux-summary-task"
        data-state={command.state}
        data-enter={enters ? "top" : undefined}
        onAnimationEnd={enters ? (event) => event.target === event.currentTarget && played(key) : undefined}
      >
        <button
          type="button"
          className="acpmux-summary-row acpmux-summary-link"
          disabled={!toolCallId && !(openTasks && (command.processId || command.id))}
          onClick={() => {
            onFollow?.();
            if (openTasks && (toolCallId || command.processId || command.id)) {
              openTasks({ toolCallId, processId: command.processId, id: command.id });
              return;
            }
            if (!toolCallId) return;
            void openProcessTerminal(toolCallId);
          }}
        >
          <Icon name="terminal" size={ROW_ICON} row />
          <span className="acpmux-summary-text acpmux-summary-task__body">
            <span className="acpmux-summary-task__description">{sent ?? detail ?? command.command}</span>
            {(sent || detail) && <span className="acpmux-summary-task__command">{command.command}</span>}
          </span>
          <span className="acpmux-summary-meta">
            {live && command.startedAt !== undefined ? (
              <RunningElapsed startedAt={command.startedAt} />
            ) : (
              t(COMMAND_STATE[command.state])
            )}
          </span>
        </button>
        {live && stopId(command) && onStop && <StopButton id={stopId(command)!} name={command.command} stop={onStop} />}
      </li>
    );
  };
  // Keep every card and overflow control in one keyed child list. A task can move from running to
  // finished without remounting, so a focused card keeps its DOM node and terminal affordance.
  const cards: ReturnType<typeof row>[] = [];
  for (let i = 0; i < running.length; i += 1) cards.push(row(running[i]!));
  for (let i = 0; i < finished.length; i += 1) cards.push(row(finished[i]!));
  if (onOpenInPane && commands.length > 5) {
    cards.push(
      <li key="open-in-pane">
        <button type="button" className="acpmux-summary-more" onClick={onOpenInPane}>
          <Icon name="pane.split.right" size={ROW_ICON} row />
          {t("summary.openInPane")}
        </button>
      </li>,
    );
  }
  return (
    <section className="acpmux-summary-section acpmux-summary-tasks" aria-label={title}>
      <h3 className="acpmux-summary-title">{title}</h3>
      <SummaryTaskClock live={running.length > 0}>
        <ul className="acpmux-summary-list">{cards}</ul>
      </SummaryTaskClock>
    </section>
  );
}
