// The composer hat's top bar as something to thumb through (hatHeader.experiment.ts `strip` and
// `cards`; Leo, 2026-11-20: "we need to be able to like thumb through them like a Rolodex or whatever
// at the top ... you hover over it, and then on each one, it's like there's a slight pop ... perhaps
// the text itself maybe changes like on the top of the composer hat ... you mouse over it, and then
// you can just go and go and go"). One mark per running line, in the header's icon slot: its harness's
// (Claude, Codex, ...), a started chat's, or a command's terminal. Pointing at a mark changes nothing:
// the header keeps its words (Leo, 2026-11-27, on the hover that swapped them for one line's title and
// latest step: "tdont think we should have this hover anymore it's really bad"). A click on a mark
// opens its line and stops there, so it never also folds the hat.
//
// The marks are pointer twins of the list's lines (aria-hidden): the header button stays the one
// keyboard control, and the open list reaches each line, as the stacked marks do today.
//
// After the one line's words (`trail`) a background command is no bare terminal mark but a chip that
// says what it is: its name (its description or short command), how long it has run, and a stop at
// its end (cmux#65782: the hat read "2 background commands running" then two bare >_ marks, and the
// person asked "what is the purpose of this?"). A click on a chip opens the command's live output
// beside the chat, as a mark's click does; its stop ends only that command.
import { type CSSProperties, type MouseEvent, useState } from "react";
import { useT } from "../../../chat/transcript/i18n";
import { Icon } from "../../../chat/transcript/icons/Icon";
import { rowIconSize } from "../../../chat/transcript/icons/iconSize";
import { AgentIdentity } from "../../../chat/transcript/subagents/AgentIdentity";
import { SUBAGENT_FALLBACK } from "../../../chat/transcript/subagents/agentIdentityModel";
import { agentTone } from "../../../chat/transcript/subagents/agentTones";
import { SILENT_TURN_ICON, trayItemKey, type TrayItem } from "./runningTray";
import { Elapsed } from "./Elapsed";
import type { BackgroundCommand } from "../../../chat/transcript/session-info/processes";
import { Tooltip } from "../../../ui/Tooltip";

const ROW_ICON = rowIconSize(12);

/// The most marks the deck draws; the rest are "+N more", which opens the hat like the header does.
export const DECK_MARKS = 8;

type Mark = { harness?: string; tone?: number; icon: string };

/// A line's mark, as its line draws it (SubagentTray.tsx `stackMarks`), one per line here: each
/// command its own terminal, so each can be named and opened.
function markOf(item: TrayItem, chatHarness: string | undefined): Mark {
  if (item.kind === "agent")
    return { harness: item.agent.harness ?? chatHarness, tone: agentTone(item.agent.id), icon: SUBAGENT_FALLBACK };
  if (item.kind === "session")
    return { harness: item.session.harness, tone: agentTone(item.session.sessionId), icon: "agent.chat" };
  if (item.kind === "turn") return { icon: SILENT_TURN_ICON };
  return { icon: "terminal" };
}

export function HatHeadDeck({
  items,
  chatHarness,
  look,
  at = "lead",
  onOpenItem,
  nameOf,
  stopCommand,
}: {
  /// What runs, in the header's order (trayHeadOrder.ts, longest-running first).
  items: readonly TrayItem[];
  chatHarness: string | undefined;
  look: "strip" | "cards";
  /// Where it sits in the row: leading the words in the icon column, or after them (the one-line hat's
  /// `trail` arm, hatLine.experiment.ts).
  at?: "lead" | "trail";
  onOpenItem: (item: TrayItem) => void;
  /// A line's name, as the hat's lines name it: set, the `trail` deck draws each background command
  /// as a named chip with its time and stop (``CommandChip``); unset, as a mark.
  nameOf?: (item: TrayItem) => string;
  /// Stops one background command (`_acpmux/process/kill`); undefined for one it cannot stop (a
  /// command only the transcript knows has no process id), whose chip then draws no stop.
  stopCommand?: (command: BackgroundCommand) => (() => Promise<unknown>) | undefined;
}) {
  const t = useT();
  const shown = items.slice(0, DECK_MARKS);
  const rest = items.length - shown.length;
  const chips = at === "trail" && look === "strip" && nameOf !== undefined;
  const chipped = chips && shown.some((item) => item.kind === "command");
  // After the one line's words (`trail`) the deck keeps all DECK_MARKS slots, empty ones too, so "+N
  // more" sits in one place however many lines run and the bar never re-lays out as lines come and go.
  // A chip has its own width, so a deck with one keeps no empty slots.
  const blanks = at === "trail" && !chipped ? DECK_MARKS - shown.length : 0;
  return (
    <span className="acpmux-hat-deck" data-look={look} data-at={at} aria-hidden="true">
      {shown.map((item, index) => {
        const key = trayItemKey(item);
        if (chips && item.kind === "command")
          return (
            <CommandChip
              key={key}
              deckKey={key}
              command={item.command}
              name={nameOf(item)}
              stopLabel={t("tray.stopCommand")}
              stop={stopCommand?.(item.command)}
              onOpen={() => onOpenItem(item)}
            />
          );
        const mark = markOf(item, chatHarness);
        return (
          <span
            key={key}
            className="acpmux-hat-deck__mark"
            aria-hidden="true"
            data-deck-key={key}
            // The deck's order: the first card on top, each later one tucked under it.
            style={{ "--acpmux-deck-index": index, zIndex: shown.length - index } as CSSProperties}
            onClick={(event) => {
              event.stopPropagation();
              onOpenItem(item);
            }}
          >
            <span className="acpmux-hat-deck__face">
              {mark.harness !== undefined || mark.tone !== undefined ? (
                <AgentIdentity
                  harness={mark.harness}
                  tone={mark.tone}
                  size={ROW_ICON}
                  fallback={mark.icon}
                  plain
                  blankUnknown
                />
              ) : (
                <Icon name={mark.icon} size={ROW_ICON} row />
              )}
            </span>
          </span>
        );
      })}
      {Array.from({ length: blanks }, (_, index) => (
        <span key={`blank-${index}`} className="acpmux-hat-deck__mark" data-blank aria-hidden="true">
          <span className="acpmux-hat-deck__face" style={{ width: ROW_ICON, height: ROW_ICON }} />
        </span>
      ))}
      {rest > 0 && <span className="acpmux-summary-meta acpmux-hat-deck__rest">{t("tools.more", { n: rest })}</span>}
    </span>
  );
}

/// A running background command on the one line (cmux#65782): its terminal mark, its name, how long it
/// has run and, where it can be stopped, a stop that shows while the pointer is on the chip (it keeps
/// its room, so the chip never changes width). A pointer twin of its line in the open list, which keeps
/// the keyboard's open and Stop. A click opens its live output; a click on the stop only stops it.
function CommandChip({
  deckKey,
  command,
  name,
  stopLabel,
  stop,
  onOpen,
}: {
  deckKey: string;
  command: BackgroundCommand;
  name: string;
  stopLabel: string;
  stop: (() => Promise<unknown>) | undefined;
  onOpen: () => void;
}) {
  const t = useT();
  // Its stop's state, for the process it was asked of: a command that comes back under a new process
  // id (the chip keeps its key, the call that started it) starts over, never inheriting the last one's.
  const [stopState, setStopState] = useState<{ process?: string; state: "idle" | "stopping" | "failed" }>({
    state: "idle",
  });
  const stopping = stopState.process === command.processId ? stopState.state : "idle";
  const onStop = (event: MouseEvent<HTMLSpanElement>) => {
    event.stopPropagation();
    if (!stop || stopping === "stopping") return;
    const process = command.processId;
    setStopState({ process, state: "stopping" });
    // Taken: the chip leaves as the process ends. A kill acpmux took that left it running can be asked again.
    stop().then(
      () => setStopState({ process, state: "idle" }),
      () => setStopState({ process, state: "failed" }),
    );
  };
  const label = stopping === "failed" ? t("subagents.stopFailed", { name: command.command }) : stopLabel;
  return (
    // The whole command, for one its name shortens (a description, or the work of `cd X && …`).
    <Tooltip label={command.command}>
      <span
        className="acpmux-hat-deck__mark acpmux-hat-command"
        aria-hidden="true"
        data-deck-key={deckKey}
        data-command-chip
        onClick={(event) => {
          event.stopPropagation();
          onOpen();
        }}
      >
        <span className="acpmux-hat-deck__face">
          <Icon name="terminal" size={ROW_ICON} row />
        </span>
        <span className="acpmux-hat-command__name">{name}</span>
        {command.startedAt !== undefined && (
          <Elapsed clock="acpmux-summary-meta acpmux-hat-command__time" since={command.startedAt} />
        )}
        {stop && (
          <Tooltip label={label}>
            <span
              className="acpmux-hat-command__stop"
              // A pointer twin, as the chip is: the open list's line keeps the keyboard's Stop.
              aria-hidden="true"
              data-state={stopping}
              data-command-stop
              onClick={onStop}
            >
              {/* icon-scale-allow: the stop square rides inside the chip's one text line */}
              <Icon name="action.stop" size={10} selected />
            </span>
          </Tooltip>
        )}
      </span>
    </Tooltip>
  );
}
