// The tray of running work at the foot of the chat (runningTray.ts): a part of the bottom stack
// right above the composer (bottomStack.css), so it never scrolls away with history and the
// transcript keeps its last row above it. It is the one place running background work shows, in a
// turn and between turns. Each running subagent, background command (inspector/processes.ts
// `backgroundCommands`, the process registry's merged with the transcript's) and chat the agent
// started is one line (AgentLine.tsx, the summary card's rows too): its icon in the theme's accent,
// its name, what it does now, how long it has run (ticking) and its state when it waits (a running
// line says it runs by its time and Stop alone, no spinner and no "Running" word; Leo, 2026-11-03). A
// click opens it: a subagent's pane or view (App.tsx `showSubagent`), a command's terminal
// (processTerminal.ts), a chat. A running subagent, and a command the registry lists, has a Stop
// square in the fixed row track and the same action in its context menu (a right-click, or Shift-F10
// and the menu key on the focused line). An agent another one spawned sits right under it.
//
// Every tray gets a header first, one item too (Leo, 2026-11-07: a lone line that opened its subagent
// on the first click "instead of expanding it"; folded, a lone item's header names it, what it does
// now and its time, `loneHeadOf`), as the Codex and Claude desktop apps head their running agents: a still running-work mark (never the spinner, which stays on each
// working line, #27103), "2 subagents · 1 command", the time since the first started as
// quiet meta right after the counts (never a column of its own far from them), and the chevron in
// the trailing column every line's chevron ends in; between turns it says "Running in background ·
// 2 subagents · 1 command". The
// header counts what runs or waits on the person kind by kind, then what ended in the list ("1
// subagent done", its failures in red) and the mark of a subagent of another model family
// (trayHeadKinds.ts; Leo, 2026-11-03: "the top should be able to split per background task/scheduled
// wait/subagent/subsession?"). A session the agent started reads as a session. A command is
// named by what its call says it does, else in words (session-info/commandRules.ts `commandRead`), a chat by its title
// and what its turn does now. A headed tray starts folded to its header, one line, so the tray never
// takes the transcript's room (https://github.com/manaflow-ai/cmux/issues/28875: two commands and a
// done subagent stood open over the chat), and the chevron opens it. The person's choice holds for
// that chat, across a switch away and back (trayFoldMemory.ts). The header expands in place, and
// its panel button (in the lines' Stop column, right before the chevron) opens the full Background
// tasks panel, as Claude's "N background commands completed, M running ›" chip opens its panel
// (Leo, 2026-11-03: "a thing like this that can either expand OR open up to this sort of thing";
// trayOpen.experiment.ts). Its
// glass is the user bubble's: the theme's text at a low strength over the backdrop, with the
// composer's hairline rim.
//
// The header is pinned (Leo 2026-10-25: "the sort of collapse at the top section, like that
// disappears for some reason at the top ... sometimes it disappears"). It went for two reasons: the
// bottom stack made the whole tray its own scroller (bottomStack.css `overflow-y: auto` on every
// part), so in a short pane, or with the list's ended cards, the header scrolled up and out with the
// lines; and it only drew with two running lines, so once one of two ended it unmounted while its
// ended cards stayed. Now the tray is a column that never scrolls: the header on top, then the list
// (running first, then the ones that ended last), the only part that scrolls. Every line is in
// it: no View all under it, the list scrolls past its five lines (Leo, 2026-11-01: "why is there even
// a view all 5 button it's useless just let it be scroll-downable"). The header shows whenever the
// tray has more than one line, running or ended.
// A line says what the agent does now in words; command rows keep their actual shell command as
// the dim activity line so a monitor's work is identifiable at a glance.
//
// A line is quiet at rest: no fill of its own inside the tray's glass, so the tray is one box, not
// a box in a box. Hovering a line that opens something fills that whole line to the tray's own
// edges (one inset), with the arrow, and the line stays lit while its menu is open; a line says its
// kind first ("Command", "Subagent") and ends in a chevron. A command's whole shell line is its
// tooltip; its menu's Stop stops only that command (`_acpmux/process/kill`), which the composer's
// Stop does not (that cancels the turn, and the command outlives it), so the item says so. (Leo 2026-10-21 on
// the strip: "why is that even highlighted in the first place? you can click on it to go
// somewhere? is that a command or a subagent?")
//
// It moves with the transcript (Leo 2026-10-26: "Like why is this not animating and, like,
// following along with the exact same things as everything else?"; trayMotion.tsx): it eases in as
// a new message does, leaves on a kept snapshot, its list opens and folds on the shared fold
// (conversation/fold.ts), a line that joins it rises in, and its header's words tick. What runs
// turns the shared spinner, never a breathing dot.
import { observeElementResize } from "../../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { flushSync } from "react-dom";
import { HatChevron } from "./HatChevron";
import {
  type CSSProperties,
  type FocusEvent,
  memo,
  type KeyboardEvent as ReactKeyboardEvent,
  type MouseEvent as ReactMouseEvent,
  type PointerEvent as ReactPointerEvent,
  type ReactElement,
  type ReactNode,
  useCallback,
  useContext,
  useEffect,
  useId,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
} from "react";
import { experimentArm } from "../../../experiments/experiment";
import { watchPress } from "../../../ui/pressRelease";
import { ContextMenu, type ContextMenuItem } from "../../../ui/ContextMenu";
import { Button } from "../../../ui/Button";
import { Tooltip } from "../../../ui/Tooltip";
import { Menu, MenuButton, MenuItem, MenuPopup } from "../../../ui/Menu";
import { foldMotion, useFold } from "../conversation/fold";
import { entranceAllowed } from "../../shared/pageReveal";
import { type PaneLanguage, usePaneLanguage, useT, type Translate } from "../i18n";
import { Icon } from "../icons/Icon";
import { rowIconSize } from "../icons/iconSize";
import { type BackgroundCommand, sendLabel, stopId } from "../session-info/processes";
import { commandRead } from "../session-info/commandRules";
import { ROW_WIDTH, trimRawCommand } from "../conversation/shortCommand";
import { currentCommandRules } from "../session-info/commandLabelSettings";
import { StopButton as ProcessStopButton } from "../session-info/TasksSection";
import {
  STATUS_LABEL,
  type SubagentStatus,
  subagentStateText,
  subagentStatus,
} from "../summary/subagentStatusListModel";
import { retrying, sessionRetry, retryWords, sessionRetryKey, type RetryQuiet } from "./retryState";
import { useConnectionQuietKeys } from "../../../ui/lasting";
import { AgentMark } from "../../shared/AgentMark";
import { AgentLine } from "./AgentLine";
import { AgentIdentity } from "./AgentIdentity";
import { SUBAGENT_FALLBACK } from "./agentIdentityModel";
import { harnessFamily } from "./agentRuns";
import { agentTone } from "./agentTones";
import { subagentProgress } from "./subagentProgress";
import { useAgentProgress } from "./agentProgressStore";
import { subagentDisplayName, subagentTaskLabel } from "./subsessions";
import { BackgroundTaskTail } from "./BackgroundTaskTail";
import { TrayAgentDetail, TrayLineFold } from "./TrayLineDetail";
import { StopButton } from "./SubagentGroup";
import { ResumeControl, type ResumeActions } from "./ResumeControl";
import { canResume } from "./resumeState";
import { useResume } from "./useResume";
import { SubagentHarnessContext, ticking } from "./subagentGroupModel";
import { Elapsed } from "./Elapsed";
import { ElapsedUnits } from "./elapsedUnits";
import { useCrownFit } from "./crownFit";
import { commandStatus, itemStart, trayItemKey, type TrayItem, SILENT_TURN_ICON } from "./runningTray";
import type { SilentTurn } from "../conversation/silentTurns";
import { backgroundTurnLabel } from "../conversation/backgroundTurns";
import { longestRunningFirst, runSince } from "./trayHeadOrder";
import { attentionFirst, type TrayCard } from "./trayAttention";
import { actionDetail, latestLine, namedAction } from "./trayDetail";
import { hatStepLook, type HatStepArm } from "./hatStep.experiment";
import { hatPhase, PHASE_DWELL_MS } from "./hatStep";
import { Dwelt, HatPhaseSlot, HatSampledSlot } from "./HatStepSlot";
import { useDwell } from "./useDwell";
import { trayPanelLook, trayRowLook, trayStopLook } from "./trayPanel.experiment";
import { trayMotionLook } from "./trayMotion.experiment";
import { trayHeadLook } from "./trayHead.experiment";
import { hatFacesLook } from "./hatFaces.experiment";
import { HatFaces, type HatFace } from "./HatFaces";
import { hatFaces } from "./hatFacesModel";
import { type TrayFoldHeadArm, trayFoldHeadLook } from "./trayFoldHead.experiment";
import { trayOpenLook } from "./trayOpen.experiment";
import { trayHeadKindsLook } from "./trayHeadKinds.experiment";
import {
  trayHead,
  trayHeadGroups,
  trayHeadLine,
  trayHeadLineSplit,
  trayHeadParts,
  type TrayHeadPart,
} from "./trayHeadKinds";
import { HeadSummary } from "./HeadSummary";
import { trayHeadHeightLook } from "./trayHeadHeight.experiment";
import { COMMAND_KIND_ICON, commandKind } from "./trayCommandKinds";
import { KIND_LINE_SEPARATOR, trayKindLineLook } from "./trayKindLine.experiment";
import { trayHeadClockLook } from "./trayHeadClock.experiment";
import { traySurfaceLook } from "./traySurface.experiment";
import { trayLatestLook } from "./trayLatest.experiment";
import { hatDoneLook } from "./hatParts.experiment";
import { hatOpenLook } from "./hatOpen.experiment";
import { SubagentCardBody, SubagentPreviewCard } from "./SubagentPreview";
import "./hatOpen.css";
import { deckOf, hatHeaderLook, hideOf } from "./hatHeader.experiment";
import { type HatLineArm, hatLineLook } from "./hatLine.experiment";
import { HatHeadDeck } from "./HatHeadDeck";
import "./hatHeader.css";
import { DoneMark, DoneCheck } from "./DoneMark";
import { Spinner } from "../conversation/icons";
import { crownBadgeAgents, crownGroups, crownHeadStatus, formatCrownBadge, subagentWordsClick } from "./crownModel";
import "./crownHat.css";
import { Tick } from "./trayMotion";
import { GlideRow, useGlide } from "./trayGlide";
import { useCountedRender } from "../perfRender";
import { useTrayMotion } from "./trayMotionModel";
import { useTraySeen } from "./traySeen";
import type { StartedSession } from "../started/startedSessions";
import { awaitsOwnWork, type Subagent } from "./subagentFold";
import type { SubagentTrayPlacement } from "./subagentTrayPlacement";
import { rememberTrayOpen, trayOpenFor } from "./trayFoldMemory";
import { HAT_OPEN_SLOP, hatDragEnd, hatDragHeight, setHatHeight, useHatHeight } from "./trayResize";
import type { TrayHandleSide } from "../chatDisplay";
import { focusRingShown } from "../../../ui/focusModality";
import { focusRoute } from "../../../ui/focusRoute";
import { RESIZE_HANDLE_PROPS } from "../../../scrollers";

const ROW_ICON = rowIconSize(12);

const itemKey = trayItemKey;

/// What a line's Stop is keyed by: a running subagent the harness stops, or a command acpmux lists; else nothing.
const stopKey = (item: TrayItem): string | undefined =>
  item.kind === "agent"
    ? item.agent.state === "running" && !item.agent.command
      ? `agent:${item.agent.id}`
      : undefined
    : item.kind === "command" && stopId(item.command)
      ? `process:${stopId(item.command)}`
      : undefined;

/// A line's menu with nothing to stop.
const NO_STOP: readonly ContextMenuItem[] = [];

type TrayListTrack = {
  readonly items: readonly TrayItem[];
  readonly finished: readonly TrayItem[];
  readonly seen: ReadonlySet<string>;
  readonly baseCards: readonly TrayCard[];
  readonly leaving: ReadonlyMap<string, Leaving>;
  readonly drawn: readonly DrawnCard[];
};

class RunStartHolder {
  value: number | undefined = undefined;

  commit(next: number | undefined): void {
    this.value = next;
  }
}

class TrayListTrackHolder {
  value: TrayListTrack;

  constructor(initial: TrayListTrack) {
    this.value = initial;
  }

  commit(next: TrayListTrack): void {
    this.value = next;
  }
}

export const SubagentTray = memo(function SubagentTray({
  items,
  finished = NO_ITEMS,
  working,
  waiting,
  onOpen,
  onOpenCommand,
  canReadTail = false,
  canOpenTerminal = true,
  onOpenSession,
  onOpenPanel,
  stop,
  stopProcess,
  resume,
  placement = "tray",
  shown,
  stepLook,
  foldHeadLook,
  lineDeckLook,
  enters = false,
  chat,
  onTuck,
  tuckSide = "middle",
  onHold,
  onSeen,
}: {
  /// What runs or waits on the person (runningTray.ts `trayItems`); the header counts these.
  items: readonly TrayItem[];
  /// What ended (runningTray.ts `finishedTrayItems`), shown as status cards after the rest.
  finished?: readonly TrayItem[];
  /// A turn runs: the header counts what runs; between turns it says background.
  working: boolean;
  waiting: ReadonlySet<string>;
  /// Shows a subagent (App.tsx `showSubagent`).
  onOpen: (id: string) => void;
  onOpenCommand?: (command: BackgroundCommand) => void;
  canReadTail?: boolean;
  /// The host opens a command's terminal (App.tsx `opensProcessTerminal`). Without it the expanded tail omits Open in terminal, which would only reveal the call.
  canOpenTerminal?: boolean;
  onOpenSession?: (sessionId: string) => void;
  /// Opens the Background tasks panel (App.tsx `openBackgroundPanel`) from the header's panel button (trayOpen.experiment.ts). Unset in Quick Chat (no right column): the header only expands.
  onOpenPanel?: () => void;
  /// Stops a running subagent, where the harness can.
  stop?: (id: string) => Promise<unknown>;
  /// Stops a registry process (`_acpmux/process/kill`).
  stopProcess?: (processId: string) => Promise<unknown>;
  /// Resume on a stopped subagent's line (ResumeControl.tsx): the chat's `resumeAgent`. The tray is outside the transcript's TurnActionsContext.
  resume?: ResumeActions;
  /// Default is the bottom tray; the alternate is fixture/Labs-driven.
  placement?: SubagentTrayPlacement;
  /// The chat on screen (App.tsx): the tray plays its exit only if its chat still shows (trayMotion.tsx `useTrayMotion`); unset, no entrance or exit.
  shown?: { readonly current: string | undefined };
  /// Pinned hat-step arm for a gallery stage (StatusSwapStage.tsx), kept when the default moves; else the experiment's.
  stepLook?: HatStepArm;
  /// Folded header arm a stage pins (trayFoldHead.experiment.ts), over the experiment's.
  foldHeadLook?: TrayFoldHeadArm;
  /// Pinned one-line hat marks arm (gallery stage or test); else the experiment's.
  lineDeckLook?: HatLineArm;
  /// The tray appears in a chat that showed without it: it eases in.
  enters?: boolean;
  /// The chat the tray belongs to; its open/fold choice holds (trayFoldMemory.ts).
  chat?: string;
  /// Tucks the hat to a pull tab on the composer's top edge (TrayPullTab.tsx): a hover chevron on the hat's top edge (Leo, 2026-11-04: "at the top of the hat, there's some sort of little thing ... a special kind of chevron"). Unset, it can't tuck.
  onTuck?: () => void;
  /// Where the tuck chevron sits on the hat's top edge, like the pull tab on the composer's (chatDisplay.ts TRAY_HANDLE_KEY).
  tuckSide?: TrayHandleSide;
  /// The hat is held: open, or hovered/focused. App.tsx's linger (trayLinger.ts) expires no finished line meanwhile. Reported on change only, and false on unmount.
  onHold?: (held: boolean) => void;
  /// The hat could be seen: on screen, page shown, window focused (traySeen.ts). App.tsx's linger counts grace only then. Reported on change only, false when it stops drawing.
  onSeen?: (seen: boolean) => void;
}) {
  // Committed renders while measuring (loadDebug.ts `loadTick` `still`): the hat redraws on events, never the clock's tick.
  useCountedRender("tray");
  const t = useT();
  // A retry waits out the shared bound before its line says so (retryState.ts `retryWords`).
  const connectionQuiet = useConnectionQuietKeys();
  const language = usePaneLanguage();
  // Harness for a subagent naming none (SubagentGroup.tsx `Avatar`).
  const chatHarness = useContext(SubagentHarnessContext);
  const listId = useId();
  // No clock here: each running time is its own leaf (Elapsed.tsx), so a tick redraws one text node, never the hat (Leo, 2026-11-09: "im still sometimes seeing a flicker on the composer/composer hat when scrolling and things are running in background aka time is ticking").
  const trayNode = useRef<HTMLElement | null>(null);
  const [narrow, setNarrow] = useState(false);
  // Room for one name in the folded header, not two: set when measured narrow (unmeasured 0px keeps two).
  const [oneName, setOneName] = useState(false);
  // Folded until opened; the choice holds per chat (trayFoldMemory.ts).
  const [opened, setOpened] = useState<boolean | undefined>(() => trayOpenFor(chat));
  // List height the person dragged to (trayResize.ts), shared by every hat.
  const hatHeight = useHatHeight();
  // Lines expand in place (TrayLineDetail.tsx); a click never navigates.
  const [expanded, setExpanded] = useState<ReadonlySet<string>>(() => new Set());
  const toggleLine = useCallback(
    (key: string) =>
      setExpanded((current) => {
        const next = new Set(current);
        if (next.has(key)) next.delete(key);
        else next.add(key);
        return next;
      }),
    [],
  );
  // Each line's Stop state: off while the request is out (and until that run ends); on refusal by acpmux or the harness the item says so and can retry.
  const [stops, setStops] = useState<ReadonlyMap<string, "stopping" | "failed">>(() => new Map());
  // Read once per tray: gallery override or dogfood key, never per tick.
  const [look] = useState(() => experimentArm(trayPanelLook));
  const [motion] = useState(() => experimentArm(trayMotionLook));
  const [row] = useState(() => experimentArm(trayRowLook));
  const [head] = useState(() => experimentArm(trayHeadLook));
  const [surface] = useState(() => experimentArm(traySurfaceLook));
  const [foldHead] = useState(() => foldHeadLook ?? experimentArm(trayFoldHeadLook));
  const [facesArm] = useState(() => experimentArm(hatFacesLook));
  const [headHeight] = useState(() => experimentArm(trayHeadHeightLook));
  const [stopLook] = useState(() => experimentArm(trayStopLook));
  const [opensArm] = useState(() => experimentArm(trayOpenLook));
  const [headClock] = useState(() => experimentArm(trayHeadClockLook));
  const [kindsArm] = useState(() => experimentArm(trayHeadKindsLook));
  const [kindLine] = useState(() => experimentArm(trayKindLineLook));
  const [latestAt] = useState(() => experimentArm(trayLatestLook));
  // What a running subagent's line says it does (hatStep.experiment.ts; Leo, 2026-11-22: "we dont show the exact calls, ever, at the top").
  const [stepArm] = useState(() => stepLook ?? (experimentArm(hatStepLook) as HatStepArm));
  const [doneLook] = useState(() => experimentArm(hatDoneLook));
  // How a line opens its target (hatOpen.experiment.ts; Lawrence, 2026-11-20: "ui for opening subagents is very confusing").
  const [openLook] = useState(() => experimentArm(hatOpenLook));
  // Top bar (hatHeader.experiment.ts; Leo, 2026-11-20: "thumb through them like a Rolodex or whatever at the top"): a deck of marks, and where the hide control sits.
  const [headerLook] = useState(() => experimentArm(hatHeaderLook));
  // One-line hat marks (hatLine.experiment.ts, design pass c-fadfd55bc5): the same deck on the line, hide control flush at its end.
  const [lineLook] = useState(() => lineDeckLook ?? experimentArm(hatLineLook));
  const showLatest = latestAt !== "tooltip";
  const latestPlacement = latestAt === "tooltip" ? undefined : latestAt;
  const agentsById = useMemo(() => {
    const map = new Map<string, Subagent>();
    for (let i = 0; i < items.length; i += 1) {
      const item = items[i]!;
      if (item.kind === "agent") map.set(item.agent.id, item.agent);
    }
    for (let i = 0; i < finished.length; i += 1) {
      const item = finished[i]!;
      if (item.kind === "agent") map.set(item.agent.id, item.agent);
    }
    return map;
  }, [items, finished]);
  // How the header reaches the Background tasks panel (Leo, 2026-11-03: "a thing like this that can either expand OR open up to this sort of thing"): a panel button beside the chevron (default), or the whole header, Claude's chip.
  const opensPanel = onOpenPanel && opensArm !== "none" ? opensArm : undefined;
  // Only the bottom stack's tray leaves on a snapshot; one in the transcript moves with it.
  const motionRef = useTrayMotion(shown, enters, placement === "tray");
  const setTrayRef = useCallback(
    (node: HTMLElement | null) => {
      trayNode.current = node;
      return motionRef(node);
    },
    [motionRef],
  );
  useLayoutEffect(() => {
    const node = trayNode.current;
    if (!node) return;
    const doc = node.ownerDocument;
    const applyWidth = (nextNarrow: boolean, nextOneName: boolean) => {
      setNarrow((current) => (current === nextNarrow ? current : nextNarrow));
      setOneName((current) => (current === nextOneName ? current : nextOneName));
    };
    let lastNarrow: boolean | undefined;
    let lastOneName: boolean | undefined;
    let dirtyWhileHidden = false;
    if (isPageHidden(doc)) {
      dirtyWhileHidden = true;
    } else {
      const initialWidth = node.getBoundingClientRect().width;
      lastNarrow = initialWidth <= 400;
      lastOneName = initialWidth > 0 && initialWidth <= 400;
      applyWidth(lastNarrow, lastOneName);
    }
    const stopResize = observeElementResize(node, (entry) => {
      if (isPageHidden(doc)) {
        dirtyWhileHidden = true;
        return;
      }
      const width = entry?.contentRect.width ?? node.getBoundingClientRect().width;
      if (width <= 0) return;
      const nextNarrow = width <= 400;
      const nextOneName = width <= 400;
      if (nextNarrow === lastNarrow && nextOneName === lastOneName) return;
      lastNarrow = nextNarrow;
      lastOneName = nextOneName;
      return () => {
        flushSync(() => applyWidth(nextNarrow, nextOneName));
      };
    });
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden || !dirtyWhileHidden) return;
      dirtyWhileHidden = false;
      const width = node.getBoundingClientRect().width;
      if (width <= 0) return;
      const nextNarrow = width <= 400;
      const nextOneName = width <= 400;
      if (nextNarrow === lastNarrow && nextOneName === lastOneName) return;
      lastNarrow = nextNarrow;
      lastOneName = nextOneName;
      applyWidth(nextNarrow, nextOneName);
    }, doc);
    return () => {
      stopVisibility();
      stopResize();
    };
  }, []);
  // The header stays while any line exists, so one of two ending never removes it.
  // One item heads the hat like several (Leo, 2026-11-07: "when I click into it and it's only the one sub-agent, like the fact that it immediately brings me over to the sub-agent instead of expanding it is, like, ooh"): folded, it names the item, its activity and time; a click expands in place and the inner line opens it.
  const lone = items.length + finished.length === 1 ? (items[0] ?? finished[0]) : undefined;
  const headed = items.length + finished.length > 0;
  // A header that opens the panel never expands in place; a single-item crown navigates directly.
  // The crown omits finished turns (crownModel.ts `crownGroups`), so count what it shows.
  let crownCount = items.length;
  for (let i = 0; i < finished.length; i += 1) {
    if (finished[i]!.kind !== "turn") crownCount += 1;
  }
  const open =
    foldHead === "crown" && crownCount === 1 ? false : !headed || (opened === true && opensPanel !== "header");
  // `hide` arm (hatOpen.experiment.ts): a headed hat hides from a header button, not the top edge.
  const hidesInHead = Boolean(onTuck) && headed && openLook === "hide";
  // `eye`, `pill`, `bar` arms (hatHeader.experiment.ts): hide control in the top bar instead of the top-edge tab.
  // The one-line hat has no hide eye (Leo, 2026-11-27: "remove the hide eye icon"); it tucks from the top-edge tab.
  const hideAt = onTuck && headed && !hidesInHead ? hideOf(headerLook) : undefined;
  // The list folds on the shared fold, height only (no fade), from the header's chevron.
  // A fold while the page is away (hidden, or first frames back) applies at once: shared
  // page-reveal gate (shared/pageReveal.ts), read only when the fold changes.
  const { present: foldPresent, ref: foldRef } = useFold(open, entranceMayRun, false);
  // A fold makes the list inert under a focused line or Stop: focus moves to the header, never the
  // body. With no motion the focused line leaves in the same commit, so whether focus was in the
  // list is tracked as it moves (onFocus/onBlur below), not read after the commit.
  const headButton = useRef<HTMLButtonElement | null>(null);
  // "+N more" and the time move as one trailing segment: a width change before them glides them
  // instead of jumping (trayGlide.ts `useGlide`). So do the counts after the subagent icons
  // (HatFaces.tsx): the icons' row takes its width at once, and the words glide on transform, never
  // an eased layout width (the feel harness's layout-shift check); the icons' held count starts that
  // glide in its own commit (GlideRow, HatFaces.tsx).
  const headGlide = useGlide(
    headButton,
    ":scope > .acpmux-running-tray__more, :scope > .acpmux-running-tray__time, :scope > .acpmux-running-tray__kinds > :not(.acpmux-hat-faces)",
  );
  const focusInList = useRef(false);
  useLayoutEffect(() => {
    if (open || !focusInList.current) return;
    focusInList.current = false;
    const tray = trayNode.current;
    const focused = tray?.ownerDocument.activeElement;
    // Only if focus fell to the page (the line left with the fold) or is still in the tray (an inert
    // line). Focus put elsewhere since stays.
    const fell = !focused || focused === tray?.ownerDocument.body;
    if ((fell || tray?.contains(focused)) && focused !== headButton.current)
      focusRoute(headButton.current, "system", "the subagent tray changed");
  }, [open]);
  // Held while open, or while the pointer or keyboard focus is on it (Leo, 2026-11-07: "if you have
  // things expanded and you're looking at them, they shouldn't just disappear like that"). Enter and
  // leave only, never a move. Pointer focus (a header click) is not a hold: it would keep a folded
  // hat held after the pointer left.
  const [hovered, setHovered] = useState(false);
  const [keyboardIn, setKeyboardIn] = useState(false);
  // The tuck chevron stays away from the moment the hat expands or folds until the pointer leaves it:
  // its hover reveal on the hat's top edge read as a stray chevron popping in while the hat moved
  // (Leo, 2026-11-08: "some elements in between"). Its keyboard focus still shows it.
  const [tuckQuiet, setTuckQuiet] = useState(false);
  // The crown's hover rests after a toggle until the pointer moves: the fold moves the bar and lines
  // under a still pointer, and WebKit keeps a stale :hover that lights the line landing under it.
  const [headQuiet, setHeadQuiet] = useState(false);
  const headQuietAt = useRef<{ x: number; y: number } | null>(null);
  const held = (headed && open) || hovered || keyboardIn;
  const holdTo = useRef(onHold);
  useLayoutEffect(() => {
    holdTo.current = onHold;
  });
  useEffect(() => {
    holdTo.current?.(held);
  }, [held]);
  useEffect(
    () => () => {
      holdTo.current?.(false);
    },
    [],
  );
  useTraySeen(trayNode, headed, onSeen);
  // A line joining the open list grows in from 0 height; a leaving line keeps its node and folds to
  // 0 (`TrayRow`, shared fold), so neighbors move with it, never pop (Leo, 2026-11-07: "the things
  // coming, they shouldn't just, like, pop in, burst in, like, appear instantly, and, like,
  // disappear instantly"). Lines drawn initially or brought back by a fold are simply there. With no
  // motion (Reduce Motion, the host's switch, page away: shared/pageReveal.ts) lines come and go at
  // once. A burst (more than ARRIVALS_PER_UPDATE, e.g. a reconnect catch-up) is also instant, as the
  // transcript's live rows are, keeping the arrived and leaving sets small. Lines are compared only
  // when the lists change (an event), never per tick, so a long ended history costs nothing per second.
  const [arrived, setArrived] = useState<ReadonlySet<string>>(NO_ARRIVALS);
  // Leaving lines, each with its last card and drawn position; the open list's last drawn lines,
  // which a leaving line is taken from.
  const [leaving, setLeaving] = useState<ReadonlyMap<string, Leaving>>(NO_LEAVING);
  /// A leaving line folded away: it unmounts.
  const gone = useCallback(
    (key: string) =>
      setLeaving((current) => {
        if (!current.has(key)) return current;
        const next = new Map(current);
        next.delete(key);
        return next;
      }),
    [],
  );
  /// A line's entrance has started: it never replays.
  const played = useCallback(
    (key: string) =>
      setArrived((current) => {
        if (!current.has(key)) return current;
        const next = new Set(current);
        next.delete(key);
        return next;
      }),
    [],
  );
  // What runs by name, newest first: computed when the items change (an event), never per tick.
  // The width the list's scrollbar takes, if it takes any (a classic, always-shown scrollbar): the
  // lines give it their end inset (subagents.css `--acpmux-tray-inset-end`), so their Stop and chevron
  // columns stay under the header's (Leo, 2026-11-03: "all that alignment can be done better ... the
  // chevrons with the stop symbols"), and the header never moves as the hat opens or folds (Leo,
  // 2026-11-14: "don't do that for the composer hat"). One observer on the list while it is mounted;
  // it disconnects with the list.
  const [gutter, setGutter] = useState(0);
  const listRef = useCallback((node: HTMLUListElement | null) => {
    if (!node) return undefined;
    const doc = node.ownerDocument;
    let lastGutter: number | undefined;
    let dirtyWhileHidden = false;
    if (isPageHidden(doc)) {
      dirtyWhileHidden = true;
    } else {
      const initialWidth = node.offsetWidth;
      if (initialWidth > 0) {
        const initialGutter = Math.max(0, initialWidth - node.clientWidth);
        lastGutter = initialGutter;
        setGutter((current) => (current === initialGutter ? current : initialGutter));
      }
    }
    const stopResize = observeElementResize(node, () => {
      if (isPageHidden(doc)) {
        dirtyWhileHidden = true;
        return;
      }
      if (node.offsetWidth <= 0) return;
      const next = Math.max(0, node.offsetWidth - node.clientWidth);
      if (next === lastGutter) return;
      lastGutter = next;
      return () => {
        flushSync(() => setGutter((current) => (current === next ? current : next)));
      };
    });
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden || !dirtyWhileHidden) return;
      dirtyWhileHidden = false;
      const width = node.offsetWidth;
      if (width <= 0) return;
      const next = Math.max(0, width - node.clientWidth);
      if (next === lastGutter) return;
      lastGutter = next;
      setGutter((current) => (current === next ? current : next));
    }, doc);
    return () => {
      stopVisibility();
      stopResize();
      setGutter(0);
    };
  }, []);
  // The folded header leads with the longest-running item until it ends; its clock is the run's,
  // which never goes back (trayHeadOrder.ts; Leo, 2026-11-11: "the animation system is so borked and
  // unintegrated").
  const leading = useMemo(() => longestRunningFirst(items), [items]);
  const newest = useMemo(() => leadNames(t, leading), [t, leading]);
  // Commit-only holder for the run clock so a render reads the last committed clock without
  // forcing a render-phase setState retry when a run starts or clears.
  const [runStartHolder] = useState(() => new RunStartHolder());
  const since = runSince(runStartHolder.value, items);
  useLayoutEffect(() => {
    runStartHolder.commit(since);
  }, [runStartHolder, since]);
  // A header over several items: no time (`none`, each line has its own), the longest still-running
  // item's (`running`), or the run's (`run`, before). Leo, 2026-11-22, on "… 5 stopped 1h 23m 25s":
  // "what are you timing man" (trayHeadClock.experiment.ts).
  const leadStart = leading[0] === undefined ? undefined : itemStart(leading[0]);
  const itemsSince = headClock === "run" ? since : headClock === "running" ? leadStart : undefined;
  const ordered = useMemo(() => attentionFirst(items, finished, waiting), [items, finished, waiting]);
  // A lone item's header draws its own mark, as its line does.
  const headMarks = useMemo(
    () => (head === "stack" || lone ? stackMarks(leading, finished, chatHarness) : NO_MARKS),
    [head, lone, leading, finished, chatHarness],
  );
  const headCounts = useMemo(
    () =>
      trayHead(t, {
        items,
        finished,
        waiting,
        working,
        chatHarness,
        arm: kindsArm,
        separator: KIND_LINE_SEPARATOR[kindLine],
      }),
    [t, items, finished, waiting, working, chatHarness, kindsArm, kindLine],
  );
  // Each kind's mark and count (`kinds` arm), folded and open; hovering names what it counts. The
  // `groups` arms (default) count two kinds: subagents, and other backgrounded work.
  const groupsHead = foldHead === "groups" || foldHead === "group-marks";
  const headParts = useMemo(
    () =>
      groupsHead
        ? trayHeadGroups(t, { items, finished, waiting }, chatHarness)
        : foldHead === "kinds" || foldHead === "tally" || foldHead === "summary"
          ? trayHeadParts(t, { items, finished, waiting }, foldHead !== "kinds", chatHarness)
          : NO_PARTS,
    [groupsHead, foldHead, t, items, finished, waiting, chatHarness],
  );
  // The `line` arm: one plain sentence, "10 subagents working, 2 background commands running", as
  // Claude Code's (trayHeadKinds.ts `trayHeadLine`).
  const lineHead = foldHead === "line";
  // The `crown` arm (default): opaque recessed Leading Pair crown, monochrome 9+ corner sub-badges
  // for subagents and commands, direct-click single-item crown, flat direct-click rows.
  const crownHead = foldHead === "crown";
  const crown = useMemo(() => (crownHead ? crownGroups(ordered) : undefined), [crownHead, ordered]);
  const crownSingle = crownHead && Boolean(crown?.isSingle);
  const baseCards = foldPresent ? (crownHead && crown ? crown.flatList : ordered) : NO_CARDS;
  const [listTrackHolder] = useState(() => {
    const seen = new Set<string>();
    for (let i = 0; i < items.length; i += 1) seen.add(itemKey(items[i]!));
    for (let i = 0; i < finished.length; i += 1) seen.add(itemKey(finished[i]!));
    return new TrayListTrackHolder({
      items,
      finished,
      seen,
      baseCards,
      leaving: NO_LEAVING,
      drawn: foldPresent ? withLeaving(baseCards, NO_LEAVING) : NO_DRAWN,
    });
  });
  const prevTrack = listTrackHolder.value;
  let activeLeaving = leaving;
  if (!foldPresent && activeLeaving.size > 0) {
    activeLeaving = NO_LEAVING;
    setLeaving(NO_LEAVING);
  }
  let nextTrack = prevTrack;
  if (prevTrack.items !== items || prevTrack.finished !== finished) {
    // A Stop's state lasts one run: a line that ends or leaves drops it, so a run resuming under the
    // same id can be stopped again (#28533's review).
    if (stops.size > 0) {
      const stoppable = new Set<string>();
      for (let i = 0; i < items.length; i += 1) {
        const key = stopKey(items[i]!);
        if (key !== undefined) stoppable.add(key);
      }
      let hasStaleStop = false;
      for (const key of stops.keys()) {
        if (!stoppable.has(key)) {
          hasStaleStop = true;
          break;
        }
      }
      if (hasStaleStop) {
        setStops((current) => {
          const next = new Map<string, "stopping" | "failed">();
          for (const [key, value] of current) {
            if (stoppable.has(key)) next.set(key, value);
          }
          return next;
        });
      }
    }
    const keys = new Set<string>();
    for (let i = 0; i < items.length; i += 1) keys.add(itemKey(items[i]!));
    for (let i = 0; i < finished.length; i += 1) keys.add(itemKey(finished[i]!));
    const known = prevTrack.seen;
    let fresh: string[] | undefined;
    let hasUnarrivedFresh = false;
    for (const key of keys) {
      if (!known.has(key) && !activeLeaving.has(key)) {
        if (!fresh) fresh = [];
        fresh.push(key);
        if (!arrived.has(key)) hasUnarrivedFresh = true;
      }
    }
    const moves = open && foldPresent && !foldMotion.reducedMotion() && entranceMayRun();
    if (fresh && fresh.length <= ARRIVALS_PER_UPDATE && moves && hasUnarrivedFresh) {
      const newlyArrived = fresh;
      setArrived((current) => {
        const next = new Set(current);
        for (let i = 0; i < newlyArrived.length; i += 1) next.add(newlyArrived[i]!);
        return next;
      });
    }
    // A line returning while it leaves turns back in place; one that leaves keeps its node.
    let back: string[] | undefined;
    if (activeLeaving.size > 0) {
      for (const key of activeLeaving.keys()) {
        if (keys.has(key)) {
          if (!back) back = [];
          back.push(key);
        }
      }
    }
    let leftSet: Set<string> | undefined;
    for (const key of known) {
      if (!keys.has(key)) {
        if (!leftSet) leftSet = new Set();
        leftSet.add(key);
      }
    }
    let going: (readonly [string, { card: TrayCard; index: number }])[] | undefined;
    if (leftSet && leftSet.size <= ARRIVALS_PER_UPDATE && moves) {
      for (let index = 0; index < prevTrack.drawn.length; index += 1) {
        const drawn = prevTrack.drawn[index]!;
        if (!drawn.leaving && !activeLeaving.has(drawn.key) && leftSet.has(drawn.key)) {
          if (!going) going = [];
          going.push([drawn.key, { card: drawn.card, index }] as const);
        }
      }
    }
    if (back || going) {
      const next = new Map(activeLeaving);
      if (back) {
        for (let i = 0; i < back.length; i += 1) next.delete(back[i]!);
      }
      if (going) {
        for (let i = 0; i < going.length; i += 1) {
          const [key, value] = going[i]!;
          next.set(key, value);
        }
      }
      activeLeaving = next;
      setLeaving(next);
    }
    const nextDrawn = foldPresent ? withLeaving(baseCards, activeLeaving) : NO_DRAWN;
    nextTrack = { items, finished, seen: keys, baseCards, leaving: activeLeaving, drawn: nextDrawn };
  } else if (prevTrack.baseCards !== baseCards || prevTrack.leaving !== activeLeaving) {
    const nextDrawn = foldPresent ? withLeaving(baseCards, activeLeaving) : NO_DRAWN;
    nextTrack = { ...prevTrack, baseCards, leaving: activeLeaving, drawn: nextDrawn };
  }
  useLayoutEffect(() => {
    listTrackHolder.commit(nextTrack);
  }, [listTrackHolder, nextTrack]);
  // The crown's bar gives things up in one order as it narrows, never drawing one over another (crownFit.ts).
  const [crownBar, setCrownBar] = useState<HTMLDivElement | null>(null);
  useCrownFit(crownBar);
  // The crown's header says the same sentence for more than one item, on its opaque backing (Leo,
  // 2026-11-27: "i want this / new semantic text, but just bring back the opaque hat. like before").
  // A lone item keeps its own name.
  const lineText = useMemo(
    () => (lineHead || crownHead ? trayHeadLine(t, { items, finished, waiting }) : ""),
    [lineHead, crownHead, t, items, finished, waiting],
  );
  // The crown's sentence cut around its subagent words, which open their subagent (`onCrownHead`).
  const crownWords = useMemo(
    () => (crownHead ? trayHeadLineSplit(t, { items, finished, waiting }) : undefined),
    [crownHead, t, items, finished, waiting],
  );
  // One icon per subagent in the kinds header, each naming its own (HatFaces.tsx).
  const faces = useMemo(
    () => (foldHead === "kinds" && facesArm !== "lead" ? hatFaces(t, items, finished, chatHarness) : NO_FACES),
    [foldHead, facesArm, t, items, finished, chatHarness],
  );
  // The rim drag's watch (pressRelease.ts); a tray gone mid-drag leaves no listener. Above the empty
  // tray's early return so hooks run every render; with no drag it stops nothing.
  const stopRim = useRef<() => void>(undefined);
  useEffect(() => () => stopRim.current?.(), []);
  if (items.length === 0 && finished.length === 0) return null;
  // The `line` arm names no silent turn (trayHeadLine): a hat of only those has no words, so draw
  // nothing, not an empty line over the composer (chat-flow-shift-budget's compaction-steer: the
  // silent turn put a bare hat in and pushed the transcript 75px).
  if (lineHead && lineText === "") return null;
  // The `crown` arm likewise draws nothing for only finished silent turns.
  if (crownHead && !crown?.hasVisibleWork) return null;
  // Counts split by kind, then what ended and failed (trayHeadKinds.ts; Leo, 2026-11-03: "the top
  // bit aka what the collapsed area shows i think can show much more interesting stuf fthan it does
  // now").
  const counts = headCounts;
  // A measured narrow tray keeps room for counts: one mark, in the lines' icon column (unmeasured,
  // 0px, keeps all, as `oneName` keeps two names). A family already shown by drawn marks is not
  // repeated after the counts; one they leave out is.
  const drawnMarks = headMarks.slice(0, oneName ? 1 : STACK_MARKS);
  const trailingMarks: string[] = [];
  if (counts.marks.length > 0) {
    const stacked = new Set<string>();
    for (let i = 0; i < drawnMarks.length; i += 1) {
      const harness = drawnMarks[i]!.harness;
      if (harness) stacked.add(harnessFamily(harness));
    }
    for (let i = 0; i < counts.marks.length; i += 1) {
      const harness = counts.marks[i]!;
      if (!stacked.has(harnessFamily(harness))) trailingMarks.push(harness);
    }
  }
  const title = counts.text;
  // Its subagents and started chats run, or a command does: the header's mark is lit.
  let commands = 0;
  let running = 0;
  for (let i = 0; i < items.length; i += 1) {
    const item = items[i]!;
    if (item.kind === "command") commands += 1;
    else if (item.kind === "agent") {
      if (subagentStatus(item.agent, waiting) !== "waiting") running += 1;
    } else if (item.kind === "session" && item.session.state !== "waiting") {
      running += 1;
    }
  }
  // Folded, the header is the one line above the composer, so it names what runs, as Claude Code's
  // running-tasks list does (trayFoldHead.experiment.ts; Leo, 2026-11-03: "the "running" bar above
  // the composer is currently no longer usable bc it doesn't display much"): longest-running first,
  // so a new item never takes the lead (trayHeadOrder.ts). A narrow pane names only the first; the
  // rest are a count. Open, lines name them, newest first.
  // A lone item's expand/fold is one transition (Leo, 2026-11-08: "there's, like, some elements in
  // between and then things don't balance out"): its end (state, time) stays at the row's end over
  // the line's own time; its words slide to the counts and its muted step narrows on the same clock;
  // the line grows in under it on the shared fold.
  // The `tally` arm counts a lone running item like several: its mark and 1, no step words swapping
  // in (Leo, 2026-11-23: "just like how the "running a command" is inherently nonsense, and the
  // swap-in animation for it is even more additional nonsense"). Only one with nothing left to count
  // keeps its own head.
  // The `summary` arm (default) counts as tally does, in words while they fit (HeadSummary.tsx).
  const summaryHead = (foldHead === "summary" || groupsHead) && headParts.length > 0;
  const tallyHead = (foldHead === "tally" || summaryHead) && headParts.length > 0;
  const loneEnd =
    lone && !tallyHead && !lineHead ? loneHeadOf(t, language, lone, waiting, showLatest, connectionQuiet) : undefined;
  const loneHead = loneEnd && !open ? loneEnd : undefined;
  // The `kinds` arm draws each kind's mark and count, folded and open; a lone item keeps its head.
  const kindsHead = tallyHead || (foldHead === "kinds" && !loneEnd && headParts.length > 0);
  const named = !open && !loneHead && !kindsHead && !lineHead && foldHead !== "counts" && newest.length > 0;
  const shownNames = named ? newest.slice(0, foldHead === "one" || oneName ? 1 : 2) : [];
  const workText = lineHead ? lineText : loneHead ? loneHead.title : named ? shownNames.join(" · ") : title;
  // The `strip` and `cards` arms: header marks, one per running line, to thumb through. A lone
  // item's header already names it, so its mark only opens it; with nothing running, the usual marks.
  // The one-line hat (hatLine.experiment.ts) draws its deck after the words (`trail`) or leading them
  // (`lead`, `cards`). Pointing at a mark changes nothing (Leo, 2026-11-27, on the hover swapping in
  // a subagent's title and step: "tdont think we should have this hover anymore it's really bad"); a
  // click opens its line.
  // Open, lines name each with its mark in the icon column: no second row of marks after the words
  // (cmux#65782: ">_ >_ >_ >_" after the sentence, over five lines with marks at the left).
  const lineDeck = lineHead && !open && leading.length > 0 && lineLook !== "words" ? lineLook : undefined;
  const deck =
    leading.length > 0
      ? lineHead
        ? lineDeck && (lineDeck === "cards" ? "cards" : "strip")
        : deckOf(headerLook)
      : undefined;
  const headText = workText;
  const headSince = itemsSince;
  const moreCount = items.length - shownNames.length;
  // Live and ended cards share one keyed child list: a completing card moves between groups without
  // remounting, so focus and the open affordance stay put. A fully folded tray has only its header:
  // don't build hundreds of hidden rows per clock tick, but keep them while a close animation plays.
  // What waits on the person or failed leads (trayAttention.ts), so the cap never hides it. Leaving
  // lines stay where drawn until their fold ends.
  const drawn = nextTrack.drawn;
  const firstFinishedIndex = drawn.findIndex(({ card: { finished: ended }, leaving: going }) => ended && !going);
  const cards = drawn.map(({ key, card: { item, finished: ended }, leaving: going }, index) => {
    const first = index === firstFinishedIndex;
    return (
      <TrayRow
        key={key}
        rowKey={key}
        enters={arrived.has(key)}
        leaving={going}
        entered={played}
        gone={gone}
        finished={ended}
        first={first}
      >
        {crownHead ? crownRow(item) : line(item)}
      </TrayRow>
    );
  });
  // The header's click: opens the panel (`header` arm) or expands/folds the hat in place.
  const toggle = (event?: { detail?: number; clientX?: number; clientY?: number }) => {
    if (opensPanel === "header") {
      onOpenPanel?.();
      return;
    }
    setTuckQuiet(true);
    setHeadQuiet(true);
    headQuietAt.current =
      event && event.detail && event.clientX !== undefined && event.clientY !== undefined
        ? { x: event.clientX, y: event.clientY }
        : null;
    setOpened(!open);
    rememberTrayOpen(chat, !open);
  };
  // The crown's pointer: a real move (2px or more, so fractional zoom pointers or layout moves under
  // a still pointer don't count) ends the rest. With no anchor (keyboard/Escape toggle, pointer just
  // in) the first event sets it; while the fold collapses, a move only re-anchors. A press ends it
  // too, so a right-click right after a toggle shows the line's Stop.
  const onCrownPointer = (event: ReactPointerEvent<HTMLElement>) => {
    if (!headQuiet) return;
    const at = headQuietAt.current;
    if (!at || (!open && foldPresent)) {
      headQuietAt.current = { x: event.clientX, y: event.clientY };
      return;
    }
    if (Math.abs(event.clientX - at.x) >= 2 || Math.abs(event.clientY - at.y) >= 2) {
      headQuietAt.current = null;
      setHeadQuiet(false);
    }
  };
  const endCrownRest = () => {
    if (!headQuiet) return;
    headQuietAt.current = null;
    setHeadQuiet(false);
  };
  // A click on a deck mark (HatHeadDeck.tsx) opens its line as the line's own open does: a
  // subagent's view, a started chat, a command's terminal. A line with nothing to open expands the
  // hat on it.
  const openItem = (item: TrayItem) => {
    if (item.kind === "agent") return onOpen(item.agent.id);
    if (item.kind === "session" && onOpenSession) return onOpenSession(item.session.sessionId);
    if (item.kind === "command" && onOpenCommand && canOpenTerminal) return onOpenCommand(item.command);
    const key = itemKey(item);
    setExpanded((current) => (current.has(key) ? current : new Set([...current, key])));
    if (!open) toggle();
  };
  // The deck of marks to thumb through (HatHeadDeck.tsx), where the arm draws one.
  const headDeck = deck ? (
    <HatHeadDeck
      items={leading}
      chatHarness={chatHarness}
      look={deck}
      at={lineDeck === "trail" ? "trail" : "lead"}
      onOpenItem={openItem}
      // The one line names each background command with a time and a stop (cmux#65782).
      nameOf={lineDeck === "trail" ? (item) => itemName(t, item) : undefined}
      stopCommand={stopProcess ? (command) => commandStop(command, stopProcess) : undefined}
    />
  ) : null;
  // The top rim drags the list taller or shorter (trayResize.ts): it stays under the cursor, snaps
  // to line edges, lands on a whole line, and folds below half the first. A press that never moves
  // does nothing; a double-click restores the default five lines.
  const resizes = !(headed && opensPanel === "header") && !crownSingle;
  const onRimDown = (event: ReactPointerEvent<HTMLDivElement>) => {
    if (event.button !== 0) return;
    const listNode = () => trayNode.current?.querySelector<HTMLElement>(".acpmux-running-tray__list") ?? null;
    // The list in the height's units (its content box, as `--acpmux-tray-list-height` caps it):
    // current height and each line's bottom edge.
    const measure = (list: HTMLElement | null) => {
      if (!list) return { height: 0, edges: [] as number[] };
      const style = getComputedStyle(list);
      const padTop = parseFloat(style.paddingTop) || 0;
      const padBottom = parseFloat(style.paddingBottom) || 0;
      const origin = list.getBoundingClientRect().top + list.clientTop + padTop - list.scrollTop;
      const edges: number[] = [];
      const children = list.children;
      let prevRaw = -Infinity;
      for (let i = 0; i < children.length; i += 1) {
        const edge = Math.round(children[i]!.getBoundingClientRect().bottom - origin);
        if (edge > 0 && (i === 0 || edge > prevRaw)) edges.push(edge);
        prevRaw = edge;
      }
      return { height: Math.max(0, list.clientHeight - padTop - padBottom), edges };
    };
    const first = measure(open ? listNode() : null);
    const frame = { start: first.height, edges: first.edges, viewport: window.innerHeight };
    const startY = event.clientY;
    const rim = event.currentTarget;
    try {
      rim.setPointerCapture(event.pointerId);
    } catch {
      // A pointer the browser no longer tracks: the rim's own listeners still follow it.
    }
    event.preventDefault();
    let shown = open;
    // The height before the drag: a drag that folds the hat, or never passes the slop, keeps it.
    const before = hatHeight;
    let dragged = false;
    let grown = 0;
    const move = (moved: PointerEvent) => {
      grown = startY - moved.clientY;
      if (!dragged && Math.abs(grown) < HAT_OPEN_SLOP) return;
      if (!dragged && !shown && grown < 0) return;
      if (!dragged) trayNode.current?.setAttribute("data-dragging", "");
      dragged = true;
      if (!shown && headed) {
        // Opened from folded: the list mounts at the cursor's height, then is measured.
        shown = true;
        setOpened(true);
        rememberTrayOpen(chat, true);
      }
      if (frame.edges.length === 0) frame.edges = measure(listNode()).edges;
      setHatHeight(hatDragHeight(frame, grown), false);
    };
    const end = (ended?: MouseEvent) => {
      stopRim.current = undefined;
      trayNode.current?.removeAttribute("data-dragging");
      // A press that never moved does nothing: no fold, no click on what the rim lies over.
      if (!dragged) return;
      if (ended?.type === "pointerup") grown = startY - ended.clientY;
      const landed = hatDragEnd(frame, grown);
      if (landed.kind === "size") {
        setHatHeight(landed.height, true);
        return;
      }
      setHatHeight(before, false);
      if (landed.kind === "fold" && shown && headed) {
        setOpened(false);
        rememberTrayOpen(chat, false);
      }
    };
    // The hat leaving mid-drag (last line ended, rim loses capture) or a release the page never heard
    // (watchPress) ends the drag where it reached.
    stopRim.current?.();
    stopRim.current = watchPress(rim.ownerDocument, {
      pointerId: event.pointerId,
      move,
      end: (_how, ended) => end(ended),
    });
  };
  // The header's mark is accented while anything under it runs.
  const runs = running > 0 || commands > 0;
  // A card (the tray's glass, joined to the composer), the one line's too: folded, the line on its
  // own opaque backing at the composer's row height (Leo, 2026-11-27: "add the opaque backing to it
  // again with proper size"). #56287 had dropped it for a bare line.
  const carded = crownHead || items.length > 0 || surface !== "none";
  // `line` and `crown` arms: Esc tucks the open list to its header, focus on the header.
  const onKeyDown = (event: ReactKeyboardEvent<HTMLElement>) => {
    if (
      (!lineHead && !crownHead) ||
      !open ||
      !headed ||
      event.key !== "Escape" ||
      event.defaultPrevented ||
      event.nativeEvent.isComposing ||
      event.keyCode === 229 ||
      event.metaKey ||
      event.ctrlKey ||
      event.altKey ||
      event.shiftKey
    )
      return;
    event.preventDefault();
    event.stopPropagation();
    toggle();
    focusRoute(headButton.current, "system", "the composer hat folded");
  };
  /// Direct navigation for every Leading Pair crown item: never expands inline or subnests.
  function openCrownItem(item: TrayItem): (() => void) | undefined {
    if (item.kind === "agent") return () => onOpen(item.agent.id);
    if (item.kind === "command") return onOpenCommand ? () => onOpenCommand(item.command) : onOpenPanel;
    if (item.kind === "session") return onOpenSession ? () => onOpenSession(item.session.sessionId) : onOpenPanel;
    return onOpenPanel;
  }

  function crownItemTitle(item: TrayItem): string {
    if (item.kind === "command") {
      const read = commandRead(
        t,
        item.command,
        COMMAND_KIND_ICON[commandKind(item.command.command)],
        currentCommandRules(),
      );
      const named = sendLabel(t, item.command) ?? read.label;
      return item.owner ? `${subagentTaskLabel(t, item.owner)} · ${named}` : named;
    }
    return itemName(t, item);
  }

  function crownItemStatus(item: TrayItem): SubagentStatus {
    if (item.kind === "agent") return subagentStatus(item.agent, waiting);
    if (item.kind === "command") return commandStatus(item.command);
    if (item.kind === "turn") return "done";
    return sessionRetry(item.session).kind === "retrying" ? "running" : SESSION_STATUS[item.session.state];
  }

  function crownItemTime(item: TrayItem): ReactNode {
    if (item.kind === "agent") return agentTime(item.agent);
    if (item.kind === "command") return commandTime(item.command);
    if (item.kind === "turn") return <Elapsed since={item.turn.startedAt} until={item.turn.endedAt} />;
    return undefined;
  }

  function crownItemIcon(item: TrayItem): ReactNode {
    if (item.kind === "agent")
      return (
        <AgentIdentity
          className="acpmux-crown__icon-glyph"
          harness={item.agent.harness ?? chatHarness}
          tone={agentTone(item.agent.id)}
          size={14}
          fallback={SUBAGENT_FALLBACK}
          plain
        />
      );
    if (item.kind === "session")
      return (
        <AgentIdentity
          className="acpmux-crown__icon-glyph"
          harness={item.session.harness ?? chatHarness}
          tone={agentTone(item.session.sessionId)}
          size={14}
          fallback="agent.chat"
          plain
        />
      );
    return (
      <span className="acpmux-crown__icon-glyph" aria-hidden="true">
        <Icon name={item.kind === "turn" ? SILENT_TURN_ICON : "terminal"} size={14} row />
      </span>
    );
  }

  function crownStopFor(item: TrayItem): { control: ReactNode; menuItem?: ContextMenuItem } {
    if (item.kind === "agent" && item.agent.state === "running" && !item.agent.command && stop) {
      return {
        control: <StopButton agent={item.agent} stop={stop} solid />,
        menuItem: stopItem(
          stopKey(item)!,
          subagentDisplayName(t, item.agent),
          t("subagents.stop", { name: subagentDisplayName(t, item.agent) }),
          () => stop(item.agent.id),
        ),
      };
    }
    const commandStopId = item.kind === "command" ? stopId(item.command) : undefined;
    if (item.kind === "command" && commandStatus(item.command) === "running" && commandStopId && stopProcess) {
      const processId = commandStopId;
      return {
        control: (
          <ProcessStopButton
            id={processId}
            name={item.command.command}
            label={t("tray.stopCommand")}
            stop={stopProcess}
            solid
          />
        ),
        menuItem: stopItem(stopKey(item)!, item.command.command, t("tray.stopCommand"), () => stopProcess(processId)),
      };
    }
    // A stopped subagent's Resume takes Stop's slot, as on the tray's lines (ResumeControl.tsx).
    if (item.kind === "agent" && resume && canResume(item.agent, resume.retryCapabilities)) {
      return { control: <CrownResume agent={item.agent} actions={resume} />, menuItem: undefined };
    }
    return { control: undefined, menuItem: undefined };
  }

  function crownStateGlyph(status: SubagentStatus, stopControl: ReactNode): ReactNode {
    if (status === "running" || status === "idle") {
      return (
        <span className="acpmux-crown__state-slot">
          <span className="acpmux-crown__run-ind" aria-hidden="true">
            <Spinner size={12} loading />
          </span>
          {stopControl && <span className="acpmux-crown__stop-wrap">{stopControl}</span>}
        </span>
      );
    }
    if (status === "failed" || status === "stopped") {
      const mark =
        status === "failed" ? (
          <span className="acpmux-crown__fail-ind">
            <Icon name="status.failure" size={12} />
          </span>
        ) : (
          <Icon name="task.status.canceled" size={12} />
        );
      if (!stopControl)
        return (
          <span className="acpmux-crown__state-slot" aria-hidden="true">
            {mark}
          </span>
        );
      return (
        <span className="acpmux-crown__state-slot">
          <span className="acpmux-crown__run-ind" aria-hidden="true">
            {mark}
          </span>
          <span className="acpmux-crown__stop-wrap">{stopControl}</span>
        </span>
      );
    }
    if (status === "waiting") {
      return (
        <span className="acpmux-crown__state-slot">
          <span className="acpmux-crown__run-ind acpmux-crown__wait-ind" aria-hidden="true">
            <Icon name="status.needsinput" size={12} />
          </span>
          {stopControl && <span className="acpmux-crown__stop-wrap">{stopControl}</span>}
        </span>
      );
    }
    return (
      <span className="acpmux-crown__state-slot" aria-hidden="true">
        <DoneCheck />
      </span>
    );
  }

  function renderCrownTools(): ReactNode {
    const showHide = Boolean(onTuck);
    const showPanel = opensPanel === "button";
    if (!showHide && !showPanel) return null;
    return (
      <span className="acpmux-crown__tools">
        <span className="acpmux-crown__vdiv" aria-hidden="true" />
        {/* Where the bar has no room for both, Hide and Panel fold into one More menu (crownFit.ts `tools`). */}
        <span className="acpmux-crown__tool-set">
          {showHide && (
            <Tooltip label={t("tray.tuck")}>
              <Button
                bare
                type="button"
                className="acpmux-crown__tool acpmux-running-tray__tuck"
                aria-label={t("tray.tuck")}
                onClick={onTuck}
              >
                <Icon name="action.hide" size={12} />
              </Button>
            </Tooltip>
          )}
          {showPanel && (
            <Tooltip label={t("backgroundTasks.open")}>
              <Button
                bare
                type="button"
                className="acpmux-crown__tool acpmux-running-tray__open"
                aria-label={t("backgroundTasks.open")}
                onClick={onOpenPanel}
              >
                <Icon name="panel.right" size={12} />
              </Button>
            </Tooltip>
          )}
        </span>
        <Menu>
          <MenuButton
            className="acpmux-crown__tool acpmux-crown__more"
            data-menu="crown-more"
            label={t("tray.more")}
            title={t("tray.more")}
            aria-haspopup="menu"
          >
            <Icon name="action.more" size={12} />
          </MenuButton>
          <MenuPopup side="top" align="end" className="acpmux-quick-menu" label={t("tray.more")}>
            {showHide && onTuck && (
              <MenuItem className="acpmux-quick-item" onSelect={onTuck}>
                {t("tray.tuck")}
              </MenuItem>
            )}
            {showPanel && (
              <MenuItem className="acpmux-quick-item" onSelect={onOpenPanel}>
                {t("backgroundTasks.open")}
              </MenuItem>
            )}
          </MenuPopup>
        </Menu>
      </span>
    );
  }

  function renderCrownHead(): ReactNode {
    if (!crown || !crown.lead) return null;
    if (crown.isSingle) {
      const single = crown.flatList[0]!.item;
      const status = crownItemStatus(single);
      const isActive = status === "running" || status === "idle";
      const isQuietDone = status === "done" || status === "stopped";
      const time = crownItemTime(single);
      const { control: stopControl, menuItem } = crownStopFor(single);
      const onDirect = openCrownItem(single);
      const stateWord =
        single.kind === "agent"
          ? subagentStateText(t, single.agent, waiting, connectionQuiet)
          : t(STATUS_LABEL[status]);
      return menu(
        <div
          ref={setCrownBar}
          className="acpmux-crown__bar"
          data-single=""
          data-status={status}
          data-done={isQuietDone || undefined}
          data-stoppable={Boolean(stopControl) || undefined}
        >
          <Button
            bare
            type="button"
            ref={headButton}
            className="acpmux-crown__head-btn acpmux-running-tray__head"
            disabled={!onDirect}
            onClick={onDirect}
          >
            <span className="acpmux-crown__lead-group">
              <span className="acpmux-crown__icon-badge" aria-hidden="true">
                {crownItemIcon(single)}
              </span>
            </span>
            <span className="acpmux-crown__body">
              <span className="acpmux-crown__name acpmux-running-tray__title">{crownItemTitle(single)}</span>
              {!isActive && (
                <span className="acpmux-crown__state-word" data-status={status}>
                  {stateWord}
                </span>
              )}
              {/* The spinner is aria-hidden: a running or idle one says its state to a screen reader here. */}
              {isActive && <span className="acpmux-agent-line__sr">{stateWord}</span>}
            </span>
            {time !== undefined && (
              <span className="acpmux-crown__time">
                <ElapsedUnits value={true}>{time}</ElapsedUnits>
              </span>
            )}
          </Button>
          {crownStateGlyph(status, stopControl)}
          {renderCrownTools()}
        </div>,
        menuItem,
      );
    }

    const leadItem = crown.lead.item;
    const leadTime = crownItemTime(leadItem);
    const wordsClick = crownWords ? subagentWordsClick(crownWords.agents) : undefined;
    const crownWordsOpen = wordsClick?.kind === "open";
    const crownWordsName = wordsClick?.kind === "open" ? itemName(t, wordsClick.item) : undefined;
    // The bar's click: on its subagent words or badge it goes to the subagents (crownModel.ts
    // `subagentWordsClick`; Leo, 2026-12-14: "still cant see subagent transcripts"): naming one, it opens
    // it; naming several, the list shows, each row opening its own. Anywhere else (the commands' badge and
    // words, the clock), and from the keyboard (Enter or Space, no pointer target), it expands or folds the
    // list as before, whose rows each open their subagent or command.
    const onCrownHead = (event: ReactMouseEvent<HTMLButtonElement>) => {
      const target = event.detail > 0 && event.target instanceof Element ? event.target : null;
      const part = target?.closest("[data-crown-part]")?.getAttribute("data-crown-part");
      const named = part === "words" ? crownWords?.agents : part === "agents" ? crownBadgeAgents(crown) : undefined;
      const click = named ? subagentWordsClick(named) : undefined;
      const go = click?.kind === "open" ? openCrownItem(click.item) : undefined;
      if (go) {
        go();
        return;
      }
      if (click?.kind === "list" && open) return;
      toggle(event);
    };
    const statuses = crown.flatList.map((card) => crownItemStatus(card.item));
    // While the chat's own turn runs, the bar is never done, even when every item ended (cmux#85070).
    const headStatus = crownHeadStatus(statuses, crown.anyRunning, working);
    const agentBadge = crown.leadAgent ? (
      <span
        className="acpmux-crown__icon-badge"
        data-has-badge=""
        data-badge-kind="agents"
        data-crown-part="agents"
        aria-hidden="true"
      >
        {crownItemIcon(crown.leadAgent.item)}
        <span className="acpmux-crown__sub-badge" data-done={crown.agentsRunning === 0 || undefined}>
          {formatCrownBadge(crown.agentsRunning > 0 ? crown.agentsRunning : crown.agents.length)}
        </span>
      </span>
    ) : null;
    const cmdBadge = crown.leadCommand ? (
      <span className="acpmux-crown__icon-badge" data-has-badge="" data-badge-kind="commands" aria-hidden="true">
        <span className="acpmux-crown__icon-glyph">
          <Icon name="terminal" size={14} row />
        </span>
        <span className="acpmux-crown__sub-badge" data-done={crown.commandsRunning === 0 || undefined}>
          {formatCrownBadge(crown.commandsRunning > 0 ? crown.commandsRunning : crown.commands.length)}
        </span>
      </span>
    ) : null;

    return menu(
      <div
        ref={setCrownBar}
        className="acpmux-crown__bar"
        data-status={headStatus}
        data-done={(!crown.anyRunning && !working) || undefined}
      >
        <Button
          bare
          type="button"
          ref={headButton}
          className="acpmux-crown__head-btn acpmux-running-tray__head"
          aria-expanded={opensPanel === "header" ? undefined : open}
          aria-controls={open && opensPanel !== "header" ? listId : undefined}
          onClick={onCrownHead}
        >
          <span className="acpmux-crown__lead-group">
            {agentBadge}
            {cmdBadge}
          </span>
          <span className="acpmux-crown__body">
            <span className="acpmux-crown__name acpmux-running-tray__title" data-line={lineText ? "" : undefined}>
              {lineText && crownWords?.words ? (
                <>
                  {crownWords.before}
                  <Tooltip
                    label={crownWordsName ? t("subagents.open", { name: crownWordsName }) : ""}
                    disabled={!crownWordsName}
                  >
                    <span
                      className="acpmux-crown__words"
                      data-crown-part="words"
                      data-opens={crownWordsOpen ? "" : undefined}
                    >
                      {crownWords.words}
                    </span>
                  </Tooltip>
                  {crownWords.after}
                </>
              ) : (
                lineText || crownItemTitle(leadItem)
              )}
            </span>
            {!lineText && headCounts.text && <span className="acpmux-agent-line__sr">{headCounts.text}</span>}
          </span>
          {leadTime !== undefined && (
            <span className="acpmux-crown__time">
              <ElapsedUnits value={true}>{leadTime}</ElapsedUnits>
            </span>
          )}
        </Button>
        {/* Each finished row already renders its own DoneCheck; omit the redundant lone header checkmark next to the toolbar divider. */}
        {headStatus !== "done" && crownStateGlyph(headStatus, undefined)}
        {renderCrownTools()}
      </div>,
      undefined,
    );
  }

  function crownRow(item: TrayItem): ReactNode {
    const status = crownItemStatus(item);
    const isQuietDone = status === "done" || status === "stopped";
    const isActionableState = status === "waiting" || status === "failed" || status === "stopped";
    const time = crownItemTime(item);
    const onDirect = openCrownItem(item);
    const { control: stopControl, menuItem } = crownStopFor(item);
    const stateWord =
      item.kind === "agent" ? subagentStateText(t, item.agent, waiting, connectionQuiet) : t(STATUS_LABEL[status]);
    return menu(
      <div
        className="acpmux-crown__row acpmux-agent-line"
        data-status={status}
        data-done={isQuietDone || undefined}
        data-stoppable={Boolean(stopControl) || undefined}
      >
        <Button
          bare
          type="button"
          className="acpmux-crown__row-btn acpmux-agent-line__button"
          disabled={!onDirect}
          onClick={onDirect}
        >
          <span className="acpmux-crown__row-lead acpmux-lineage__icon" aria-hidden="true">
            {crownItemIcon(item)}
          </span>
          <span className="acpmux-crown__row-name acpmux-summary-text">
            <span className="acpmux-summary-agent__name">{crownItemTitle(item)}</span>
            {isActionableState && (
              <span className="acpmux-crown__state-word" data-status={status}>
                {stateWord}
              </span>
            )}
          </span>
          {!isActionableState && <span className="acpmux-agent-line__sr">{stateWord}</span>}
          {time !== undefined && <span className="acpmux-crown__time acpmux-agent-line__time">{time}</span>}
        </Button>
        {crownStateGlyph(status, stopControl)}
        <span className="acpmux-crown__nav-arrow" aria-hidden="true">
          <Icon name="disclosure.collapsed" size={12} />
        </span>
      </div>,
      menuItem,
    );
  }

  /// A line in its context menu's host. The host stays when there is nothing to stop (no items: the
  /// default right-click, no menu), so a line that ends or gets a process id is the same node and keeps
  /// focus (#28533's review).
  function menu(node: ReactElement, item: ContextMenuItem | false | undefined | "" | null) {
    return (
      <ContextMenu className="acpmux-running-tray__menu" items={item ? [item] : NO_STOP}>
        {node}
      </ContextMenu>
    );
  }

  /// The menu's Stop for one line, keyed by what it stops.
  function stopItem(key: string, name: string, label: string, run: () => Promise<unknown>): ContextMenuItem {
    const state = stops.get(key);
    const mark = (next: "stopping" | "failed") =>
      setStops((current) => {
        const updated = new Map(current);
        updated.set(key, next);
        return updated;
      });
    return {
      id: "stop",
      label: state === "failed" ? t("subagents.stopFailed", { name }) : label,
      symbol: "stop.circle",
      disabled: state === "stopping",
      destructive: true,
      onSelect: () => {
        mark("stopping");
        run().catch(() => mark("failed"));
      },
    };
  }

  function line(item: TrayItem) {
    const key = itemKey(item);
    const isOpen = expanded.has(key);
    const toggleThis = () => toggleLine(key);
    // hatOpen.experiment.ts: `row` opens what a line stands for on click, details behind its own chevron
    // button. `rolodex` previews every line in a hover card; a subagent's line opens as today, a
    // command's or chat's expands in place (output, link and Open chat do not fit a hover card).
    const opensRow = openLook === "row";
    const detailsButton = (can: boolean) =>
      openLook === "row" && can ? { open: isOpen, label: t("message.details"), onToggle: toggleThis } : undefined;
    const peek = openLook === "rolodex" ? "acpmux-hat-peek" : undefined;
    if (item.kind === "agent") {
      const parent = item.agent.parent === null ? undefined : agentsById.get(item.agent.parent);
      const agentLatest = latestLine(t, item.agent, awaitsOwnWork(item.agent));
      return (
        <>
          {menu(
            <AgentLine
              // Its task, as Claude Code's and ChatGPT's task rows read; its name moves to the tooltip.
              name={subagentTaskLabel(t, item.agent)}
              progress={subagentProgress(t, language, item.agent, { usage: false }).join(" · ") || undefined}
              progressAgent={item.agent}
              icon={SUBAGENT_FALLBACK}
              mark={item.agent.harness ?? chatHarness}
              tone={agentTone(item.agent.id)}
              plainMark
              doneLook={doneLook}
              status={subagentStatus(item.agent, waiting)}
              working={subagentStatus(item.agent, waiting) === "running"}
              state={subagentStateText(t, item.agent, waiting, connectionQuiet)}
              quiet={quietAgent(item.agent, waiting)}
              time={agentTime(item.agent)}
              depth={item.depth}
              // Kind and current action are off the line (Leo, 2026-10-31: "a lot of these subtitles are bad");
              // the tooltip keeps them under the task.
              title={agentTooltip(t, item.agent)}
              label={subagentTaskLabel(t, item.agent)}
              chevron
              trayColumns
              // A narrow tray wraps workflow progress under the title, above time and controls.
              progressAt={row === "below" || narrow ? "below" : "meta"}
              // What it did last, on its own quiet line (Leo, 2026-11-03: "Tray only, richer").
              latest={showLatest ? agentLatest : undefined}
              step={
                showLatest
                  ? agentStep(stepArm, item.agent, agentLatest, subagentStatus(item.agent, waiting))
                  : undefined
              }
              latestAt={latestPlacement}
              via={parent ? subagentTaskLabel(t, parent) : undefined}
              onOpen={() => onOpen(item.agent.id)}
              card={peek && <SubagentPreviewCard agent={item.agent} waiting={waiting} />}
              cardClassName={peek}
              disclose={detailsButton(true)}
              after={
                item.agent.state === "running"
                  ? stop && !item.agent.command && <StopButton agent={item.agent} stop={stop} solid />
                  : // A stopped one's Resume sits in Stop's column (Leo, 2026-11-12: "WHY CANT WE
                    // RESTART AGENTS THAT WERE STOPPED").
                    resume && <ResumeControl agent={item.agent} actions={resume} />
              }
            />,
            // An agent a shell call started stops with that call, not through the harness.
            stop &&
              item.agent.state === "running" &&
              !item.agent.command &&
              stopItem(
                stopKey(item)!,
                subagentDisplayName(t, item.agent),
                t("subagents.stop", { name: subagentDisplayName(t, item.agent) }),
                () => stop(item.agent.id),
              ),
          )}
          {/* The `row` arm: its chevron shows its whole task and what it does now under the line. */}
          {openLook === "row" && (
            <TrayLineFold open={isOpen}>
              <TrayAgentDetail name={subagentTaskLabel(t, item.agent)} task={item.agent.task} latest={agentLatest} />
            </TrayLineFold>
          )}
        </>
      );
    }
    if (item.kind === "command") {
      // A finished command lingers as done, failed or stopped, with its run time (trayLinger.ts); only a
      // running one stops.
      const status = commandStatus(item.command);
      const runs = status === "running";
      const processId = runs ? stopId(item.command) : undefined;
      const commandElapsed = commandTime(item.command);
      const ownerParent =
        item.owner?.parent === null || item.owner?.parent === undefined ? undefined : agentsById.get(item.owner.parent);
      // Named in words (session-info/commandRules.ts); the typed command is its tooltip and the tail's
      // first line. Mark: a rule's where one reads the command, else its kind's from the header
      // (trayCommandKinds.ts), instead of the word Command.
      const read = commandRead(
        t,
        item.command,
        COMMAND_KIND_ICON[commandKind(item.command.command)],
        currentCommandRules(),
      );
      // A subagent's command says whose it is: "Reviewer · Waiting 14m · hold".
      const named = sendLabel(t, item.command) ?? read.label;
      const openTerminal = canOpenTerminal && onOpenCommand ? () => onOpenCommand(item.command) : undefined;
      return (
        <>
          {menu(
            <AgentLine
              name={item.owner ? `${subagentTaskLabel(t, item.owner)} · ${named}` : named}
              latest={showLatest ? trimRawCommand(item.command.command, ROW_WIDTH) : undefined}
              latestAt={latestPlacement}
              latestCode
              via={ownerParent ? subagentTaskLabel(t, ownerParent) : undefined}
              title={item.command.command}
              chevron
              icon={read.icon}
              working={runs}
              status={status}
              doneLook={doneLook}
              state={t(STATUS_LABEL[status])}
              quiet={runs || status === "done"}
              expanded={opensRow && openTerminal ? undefined : isOpen}
              trayColumns
              time={commandElapsed}
              // Expands to its tail where there is one: a host that reads output or opens its terminal, or a link.
              onOpen={
                opensRow && openTerminal
                  ? openTerminal
                  : onOpenCommand || canReadTail || read.link
                    ? toggleThis
                    : undefined
              }
              card={
                peek && (
                  <SubagentCardBody
                    name={named}
                    status={status}
                    state={t(STATUS_LABEL[status])}
                    latest={item.command.command}
                  />
                )
              }
              cardClassName={peek}
              // Own details button only where the row opens something else (its terminal) and the details hold
              // more; a row that only expands keeps one chevron, so no two controls do the same thing.
              disclose={detailsButton(Boolean(openTerminal && (canReadTail || read.link || item.owner)))}
              after={
                stopProcess &&
                processId && (
                  <ProcessStopButton
                    id={processId}
                    name={item.command.command}
                    label={t("tray.stopCommand")}
                    stop={stopProcess}
                    solid
                  />
                )
              }
            />,
            stopProcess &&
              processId &&
              stopItem(stopKey(item)!, item.command.command, t("tray.stopCommand"), () => stopProcess(processId)),
          )}
          <TrayLineFold open={isOpen}>
            <BackgroundTaskTail
              command={item.command}
              open
              readOutput={canReadTail}
              link={read.link}
              owner={item.owner ? subagentTaskLabel(t, item.owner) : undefined}
              elapsed={commandElapsed}
              // The row expands in place, so the terminal (or, where none opens, App.tsx `openTrayCommand`) is
              // this explicit button, never the row's click.
              onOpenTerminal={canOpenTerminal && onOpenCommand ? () => onOpenCommand(item.command) : undefined}
              // A subagent's command: the whole line expands it, and the way to the subagent is the explicit Open
              // chat (Leo, 2026-11-07: "me clicking this, the entire box, it just feels like, okay, I would be
              // expanding this").
              onOpenOwner={item.owner && (() => onOpen(item.owner!.id))}
            />
          </TrayLineFold>
        </>
      );
    }
    if (item.kind === "turn") {
      // A silent turn (conversation/silentTurns.ts): a finished line in the command's row style, its
      // time, and opened, what it did and any words it kept to itself.
      const name = silentTurnName(t, item.turn);
      const steps = item.turn.steps.join("\n");
      return (
        <>
          <AgentLine
            name={name}
            chevron
            icon={SILENT_TURN_ICON}
            working={false}
            status="done"
            doneLook={doneLook}
            state={t(STATUS_LABEL.done)}
            quiet
            expanded={isOpen}
            trayColumns
            time={<Elapsed since={item.turn.startedAt} until={item.turn.endedAt} />}
            onOpen={steps || item.turn.reply ? toggleThis : undefined}
          />
          <TrayLineFold open={isOpen}>
            <TrayAgentDetail name={name} task={steps || undefined} latest={item.turn.reply} />
          </TrayLineFold>
        </>
      );
    }
    // The chat's retry, as every surface reads it (retryState.ts ``sessionRetry``).
    const sessionPhase = sessionRetry(item.session);
    const sessionRetrying = sessionPhase.kind === "retrying" ? sessionPhase.retry : undefined;
    const sessionState =
      retryWords(t, sessionRetrying, sessionRetryKey(item.session.sessionId), connectionQuiet) ??
      t(STATUS_LABEL[SESSION_STATUS[item.session.state]]);
    return (
      <>
        <AgentLine
          name={item.session.title}
          title={item.session.doing}
          mark={item.session.harness}
          tone={agentTone(item.session.sessionId)}
          plainMark
          chevron
          icon="agent.chat"
          status={sessionRetrying ? "running" : SESSION_STATUS[item.session.state]}
          working={sessionRetrying !== undefined || item.session.state === "running"}
          state={sessionState}
          quiet={!sessionRetrying && (item.session.state === "running" || item.session.state === "idle")}
          trayColumns
          expanded={opensRow && onOpenSession ? undefined : isOpen}
          // Only a line with something to show expands; otherwise it is quiet and disabled.
          onOpen={
            opensRow && onOpenSession
              ? () => onOpenSession(item.session.sessionId)
              : onOpenSession || item.session.doing
                ? toggleThis
                : undefined
          }
          card={
            peek && (
              <SubagentCardBody
                name={item.session.title}
                status={sessionRetrying ? "running" : SESSION_STATUS[item.session.state]}
                state={sessionState}
                latest={item.session.doing}
              />
            )
          }
          cardClassName={peek}
          // As a command's: details button only where the row opens the chat and a step exists.
          disclose={detailsButton(Boolean(onOpenSession && item.session.doing))}
        />
        <TrayLineFold open={isOpen}>
          <TrayAgentDetail
            name={item.session.title}
            latest={item.session.doing}
            onOpen={onOpenSession && (() => onOpenSession(item.session.sessionId))}
          />
        </TrayLineFold>
      </>
    );
  }

  return (
    // oxlint-disable-next-line jsx-a11y/no-noninteractive-element-interactions -- Escape tucks the open list from anywhere inside it.
    <section
      ref={setTrayRef}
      className={`acpmux-running-tray${carded && !crownHead ? " ui-glass ui-glass-floats acpmux-stack-material" : ""}`}
      // It holds still while the chat streams, ticks and scrolls: only its times tick, in their own text
      // (Elapsed.tsx). Dev budgets warn otherwise (devkit/perfBudgets.ts `still-surface`).
      data-perf-still="hat"
      aria-label={t("summary.subagents")}
      data-open={open || undefined}
      data-placement={placement}
      data-look={look}
      data-row={row}
      // Nothing runs: the ended lines sit over the composer in the settled surface, joined to its top as
      // one glass (Leo, 2026-10-31: "why is this still so bad").
      data-settled={items.length === 0 || undefined}
      // A headed tray keeps its own settled surface: slightly lighter or darker glass plus a hairline rim
      // (Leo, 2026-11-01: "you can't just have it be the exact same glass as the background").
      // traySurface.experiment.ts holds the arms.
      data-headed={headed || undefined}
      data-surface={surface}
      // Draws a card (joined to the composer as one glass, bottomStack.css) while something runs, and
      // settled in every arm with a surface, even a lone ended line, so the transcript never shows through
      // (Leo, 2026-11-02: "this running thing now looks mildly awkward").
      data-card={carded || undefined}
      // The `line` arm: the hat is one plain sentence on its card, at the chat's text size.
      data-line={lineHead || undefined}
      // The `crown` arm: opaque recessed Leading Pair crown above the borderless composer.
      data-crown={crownHead || undefined}
      data-motion={motion}
      data-narrow={narrow || undefined}
      data-head={head}
      data-head-height={headHeight}
      data-stop={stopLook}
      data-opens={(headed && opensPanel) || undefined}
      data-tucks={onTuck ? tuckSide : undefined}
      data-open-look={openLook}
      data-header-look={headerLook === "today" ? undefined : headerLook}
      data-hide-at={hideAt}
      data-sized={(resizes && hatHeight !== undefined) || undefined}
      style={
        gutter > 0 || (resizes && hatHeight !== undefined)
          ? ({
              ...(gutter > 0 ? { "--acpmux-tray-gutter": `${gutter}px` } : {}),
              ...(resizes && hatHeight !== undefined ? { "--acpmux-tray-list-height": `${hatHeight}px` } : {}),
            } as CSSProperties)
          : undefined
      }
      data-tuck-quiet={(onTuck && tuckQuiet) || undefined}
      data-hover-quiet={(crownHead && headQuiet) || undefined}
      onPointerEnter={(event) => {
        setHovered(true);
        setTuckQuiet(false);
        if (crownHead) onCrownPointer(event);
      }}
      onPointerMove={crownHead ? onCrownPointer : undefined}
      onPointerDown={crownHead ? endCrownRest : undefined}
      onPointerLeave={() => {
        setHovered(false);
        setTuckQuiet(false);
        headQuietAt.current = null;
      }}
      onKeyDown={onKeyDown}
      onFocus={(event) => setKeyboardIn(focusVisible(event))}
      onBlur={(event) => {
        const to = event.relatedTarget as Node | null;
        if (!to || !event.currentTarget.contains(to)) setKeyboardIn(false);
      }}
    >
      {!crownHead && hideAt === "bar" && (
        // The `bar` arm: a slim bar along the hat's top. A press hides the hat (a press that never dragged
        // passes through the rim); its eye-slash shows on hover.
        <Tooltip label={t("tray.tuck")}>
          <Button bare type="button" className="acpmux-hat-hide-bar" aria-label={t("tray.tuck")} onClick={onTuck}>
            {/* icon-scale-allow: the eye-slash rides inside the 10 px bar */}
            <Icon name="action.hide" size={10} />
          </Button>
        </Tooltip>
      )}
      {crownHead && crown
        ? renderCrownHead()
        : headed && (
            <button
              type="button"
              ref={headButton}
              className="acpmux-summary-row acpmux-summary-link acpmux-running-tray__head"
              data-lone={loneEnd ? "" : undefined}
              aria-expanded={opensPanel === "header" ? undefined : open}
              aria-controls={open && opensPanel !== "header" ? listId : undefined}
              onClick={toggle}
            >
              {/* The `pill` arm: the hide pill's room, leading the bar (the pill lies over it, outside the
              header's own button). */}
              {hideAt === "pill" && <span className="acpmux-hat-hide-slot" data-at="pill" aria-hidden="true" />}
              {lineHead ? (
                deck && lineDeck !== "trail" && headDeck
              ) : deck ? (
                headDeck
              ) : summaryHead ? (
                <HeadSummary
                  t={t}
                  parts={headParts}
                  separator={KIND_LINE_SEPARATOR[kindLine]}
                  markSize={ROW_ICON}
                  mark={(part) => <KindMark part={part} chatHarness={chatHarness} />}
                  nameOf={(item) => itemName(t, item)}
                  countOnly={foldHead === "group-marks"}
                />
              ) : kindsHead ? (
                <HeadKinds
                  t={t}
                  parts={headParts}
                  separator={KIND_LINE_SEPARATOR[kindLine]}
                  chatHarness={chatHarness}
                  tally={tallyHead}
                  faces={
                    !tallyHead && faces.length > 0 && facesArm !== "lead" ? (
                      <GlideRow value={headGlide}>
                        <HatFaces
                          faces={faces}
                          size={ROW_ICON}
                          narrow={narrow}
                          arm={facesArm}
                          onOpen={onOpen}
                          onOpenSession={onOpenSession}
                        />
                      </GlideRow>
                    ) : undefined
                  }
                />
              ) : (head === "stack" || lone) && drawnMarks.length > 0 ? (
                // The lines' own marks side by side, each in its subagent's tone (trayHead.experiment.ts), as the
                // sidebar's status row stacks them.
                <span className="acpmux-running-tray__stack" data-tray-stack aria-hidden="true">
                  {drawnMarks.map((mark) => (
                    <AgentIdentity
                      key={mark.key}
                      className="acpmux-running-tray__stack-mark"
                      harness={mark.harness}
                      tone={mark.tone}
                      size={ROW_ICON}
                      fallback={mark.icon}
                      plain
                      blankUnknown={mark.tone !== undefined}
                    />
                  ))}
                </span>
              ) : (
                // The `bare` arm: the blank slot stays so the counts keep the lines' text column
                // (desktop.css --grid-tray-text).
                <span
                  className="acpmux-lineage__icon"
                  data-state={runs ? "running" : "done"}
                  // An empty stack keeps the slot blank, never the ring.
                  data-blank={head === "bare" || head === "stack" || undefined}
                  aria-hidden="true"
                >
                  <Icon name={head === "session" ? "agent.session" : HEAD_ICON} size={ROW_ICON} row />
                </span>
              )}
              {/* Its words slide as a status line hands over: a new name joining, the lone item's task (Leo,
              2026-11-07); its counts roll in place (trayMotion.tsx `Tick`). */}
              {/* A deck takes the counts' place, so its words stay: the summary. */}
              {(!kindsHead || deck) && (
                // Held at least PHASE_DWELL_MS: twenty subagents joining in a burst is one change of words, not
                // twenty (Leo, 2026-11-22: "huge churn in numbers"; feel-composer-hat.test.ts). A fold or unfold is
                // the reader's own change, so the key makes the words change at once; it also separates them from
                // the "+N more" count's Dwelt.
                <Dwelt key={open ? "open:words" : "folded:words"} value={headText} dwellMs={PHASE_DWELL_MS}>
                  {(text) => (
                    <Tick className="acpmux-summary-text acpmux-running-tray__title" text={text} steadyCounts slide />
                  )}
                </Dwelt>
              )}
              {/* Kept while the hat is open, faded out in place (subagents.css), so it never leaves or comes
              back at once; it gives way to the counts first, so its room costs them nothing. */}
              {loneEnd?.agent && loneEnd.status === "running" && !loneEnd.retry && stepArm !== "exact"
                ? showLatest &&
                  agentStep(stepArm, loneEnd.agent, loneEnd.latest, loneEnd.status, "acpmux-running-tray__latest")
                : loneEnd?.latest &&
                  loneEnd.latest !== loneEnd.title && (
                    <Tick
                      className={`acpmux-running-tray__latest${loneEnd.latestCode ? " is-code" : ""}`}
                      text={loneEnd.latest}
                      slide
                    />
                  )}
              {/* The one line's `trail` marks, after its words (hatLine.experiment.ts). */}
              {lineDeck === "trail" && headDeck}

              {loneHead?.agent && <LoneProgress agent={loneHead.agent} fallback={loneHead.progress} />}
              {/* Open (or in the counts arm), what ended failed, in the danger colour, and a subagent of
              another model family by its harness's mark, as its line draws it. */}
              {!named && !loneEnd && !kindsHead && counts.failed > 0 && (
                <span className="acpmux-running-tray__failed">
                  {title && <span aria-hidden="true">· </span>}
                  {t("summary.subagents.failed", { n: counts.failed })}
                </span>
              )}
              {/* A family the stacked marks already draw is not drawn again here. The one line is words only
                  (hatLine.experiment.ts `words`; its deck arms draw the marks), so it draws none. */}
              {!named && !loneEnd && !kindsHead && !lineHead && trailingMarks.length > 0 && (
                <span className="acpmux-running-tray__marks" data-tray-marks>
                  {trailingMarks.map((harness) => (
                    <AgentMark key={harness} agent={harness} size={ROW_ICON} label={harness} />
                  ))}
                </span>
              )}
              {/* The rest of the names, one word space after them (subagents.css); its count rolls in place
              and its "+" sits on the figures' centre (Typography.tsx `Sign`). */}
              {named && moreCount > 0 && (
                <Dwelt key={open ? "open" : "folded"} value={moreCount} dwellMs={PHASE_DWELL_MS}>
                  {(n) => (
                    <Tick
                      className="acpmux-summary-meta acpmux-running-tray__more"
                      text={t("tools.more", { n })}
                      steadyCounts
                    />
                  )}
                </Dwelt>
              )}
              {/* Quiet meta right after the counts, never a column of its own far from them. */}
              {loneEnd ? (
                // A lone item's state and time end the row, as its line's would (AgentLine.tsx trail). A failed or
                // waiting state word takes its line's tone (summary.css): folded, the header is all that says so.
                <span className="acpmux-summary-meta acpmux-running-tray__time" data-lone data-status={loneEnd.status}>
                  {loneEnd.status === "done" ? (
                    <DoneMark state={loneEnd.state} time={loneEnd.time} look={doneLook} checkInSlot />
                  ) : loneEnd.status === "running" && !loneEnd.retry && since !== undefined ? (
                    // The run's clock, not the item's: if a longer one ended, the header's time must never go back
                    // (trayHeadOrder.ts `runSince`; review of cmux#41078).
                    <Elapsed since={since} />
                  ) : loneEnd.status === "running" && !loneEnd.retry && loneEnd.time !== undefined ? (
                    loneEnd.time
                  ) : (
                    <>
                      <span className="acpmux-running-tray__lone-state">{loneEnd.state}</span>
                      {loneEnd.time !== undefined && (
                        <>
                          {" · "}
                          {loneEnd.time}
                        </>
                      )}
                    </>
                  )}
                </span>
              ) : lineHead ? null : headSince !== undefined ? ( // The clock is the time element itself, so a range over it holds only its text.
                <Elapsed clock="acpmux-summary-meta acpmux-running-tray__time" since={headSince} />
              ) : (
                <span className="acpmux-summary-meta acpmux-running-tray__time" aria-hidden />
              )}
              {/* The panel button's room, in the lines' Stop column: the button lies over it, outside the
              header's own button (a button holds no button). */}
              {/* The `hide` arm (hatOpen.experiment.ts): the hide control's room in the header, one column
              before the panel button's, so it never sits where the expand chevron is. */}
              {hidesInHead && <span className="acpmux-running-tray__hide-slot" aria-hidden="true" />}
              {hideAt === "eye" && <span className="acpmux-hat-hide-slot" data-at="eye" aria-hidden="true" />}
              {opensPanel === "button" && (!lineHead || open) && (
                <span className="acpmux-running-tray__open-slot" aria-hidden="true" />
              )}
              {/* The one trailing column every line's chevron ends in. */}
              {!lineHead && (
                <span className="acpmux-running-tray__status">
                  {/* It points the way the hat goes, up while folded (the hat opens upward from the composer),
                down while open, never a sideways arrow that reads as going somewhere (Leo, 2026-11-07,
                on a lone line that navigated on its first click). It stays at the row's end, in the
                lines' chevron column: a chevron centred on the hat's bottom edge (Leo, 2026-11-07: "I
                feel like the chevron for the composer hat would maybe be nicer at the bottom. Do you
                think? I'm not sure.") floated mid-row over the header in the gallery. */}
                  <span className="acpmux-running-tray__chevron" data-open={open || undefined}>
                    <HatChevron />
                  </span>
                </span>
              )}
            </button>
          )}
      {foldPresent && (
        // While it folds away its lines are out of reach: no focus, no reading.
        <div
          ref={foldRef}
          className="acpmux-running-tray__fold"
          inert={!open || undefined}
          aria-hidden={!open || undefined}
          onFocus={() => {
            focusInList.current = true;
          }}
          onBlur={(event) => {
            // Only focus moving to another control leaves the list. A blur to nothing (focused line removed or
            // made inert by the fold, window losing focus) keeps it, for the effect above to resolve.
            const to = event.relatedTarget as Node | null;
            if (to && !event.currentTarget.contains(to)) focusInList.current = false;
          }}
        >
          <ul ref={listRef} id={listId} className="acpmux-running-tray__list">
            {cards}
          </ul>
        </div>
      )}
      {resizes && (
        // The rim's grabber: a thin band along the hat's top edge under the tuck chevron (later in order, so
        // it keeps its clicks). Pointer only; the header stays the keyboard's.
        <div
          className="acpmux-running-tray__rim"
          {...RESIZE_HANDLE_PROPS}
          title={t("tray.resize")}
          aria-hidden="true"
          onPointerDown={onRimDown}
          onDoubleClick={() => setHatHeight(undefined, true)}
        />
      )}
      {!crownHead && hidesInHead && (
        // The `hide` arm: the header's own hide button over its slot, shown on hat hover or keyboard focus;
        // the top edge keeps only the resize rim.
        <Tooltip label={t("tray.tuck")}>
          <Button
            bare
            type="button"
            className="acpmux-running-tray__hide"
            data-with-panel={opensPanel === "button" || undefined}
            aria-label={t("tray.tuck")}
            onClick={onTuck}
          >
            <Icon name="action.hide" size={ROW_ICON} row />
          </Button>
        </Tooltip>
      )}
      {!crownHead && (hideAt === "eye" || hideAt === "pill") && (
        // The `eye` arm: a small eye-slash circle in the bar's trailing controls, always shown in muted ink.
        // The `pill` arm: a glass pill leading the bar, attached to the hat's edge. Each lies over its header
        // slot, outside the header's own button.
        <Tooltip label={t("tray.tuck")}>
          <Button
            bare
            type="button"
            className="acpmux-hat-hide"
            data-at={hideAt}
            data-with-panel={opensPanel === "button" || undefined}
            aria-label={t("tray.tuck")}
            onClick={onTuck}
          >
            <Icon name="action.hide" size={hideAt === "eye" ? 12 : ROW_ICON} row={hideAt !== "eye"} />
          </Button>
        </Tooltip>
      )}
      {!crownHead && onTuck && !hidesInHead && !hideAt && (
        <Tooltip label={t("tray.tuck")}>
          <Button bare type="button" className="acpmux-running-tray__tuck" aria-label={t("tray.tuck")} onClick={onTuck}>
            <Icon name="disclosure.expanded" size={12} />
          </Button>
        </Tooltip>
      )}
      {!crownHead && headed && opensPanel === "button" && (!lineHead || open) && (
        <Tooltip label={t("backgroundTasks.open")}>
          <Button
            bare
            type="button"
            className="acpmux-running-tray__open"
            aria-label={t("backgroundTasks.open")}
            onClick={onOpenPanel}
          >
            <Icon name="panel.right" size={ROW_ICON} row />
          </Button>
        </Tooltip>
      )}
    </section>
  );
});

/// A subagent's state word is skipped when its glyph says it: done, or running under the spinner.
/// Waiting, failed, stopped and retry keep theirs.
const quietAgent = (agent: Subagent, waiting: ReadonlySet<string>) => {
  if (retrying(agent)) return false;
  const status = subagentStatus(agent, waiting);
  return status === "done" || status === "running";
};

/// What the line no longer says, in its tooltip: the whole task (the line may cut it), the name when
/// the line shows the task, the kind (Explore, general-purpose) and, while running, what it does now.
function agentTooltip(t: Translate, agent: Subagent): string | undefined {
  const doing =
    agent.state !== "running"
      ? undefined
      : agent.actionShell
        ? actionDetail(t, agent.action, true)
        : namedAction(t, agent.action);
  const label = subagentTaskLabel(t, agent);
  const name = subagentDisplayName(t, agent);
  const lines = [
    agent.task,
    name !== label && name !== agent.task ? name : undefined,
    agent.kind && agent.kind !== agent.name ? agent.kind : undefined,
    doing,
  ];
  return lines.filter((line): line is string => Boolean(line)).join("\n") || undefined;
}

/// What a lone item's folded header says (SubagentTray.tsx `lone`): its line's name, current action
/// (as its line's latest), status, state word and time.
type LoneHead = {
  title: string;
  latest?: string;
  latestCode?: boolean;
  status: SubagentStatus;
  state: string;
  /// Its time, ticking in its own leaf while it runs (Elapsed.tsx).
  time?: ReactNode;
  /// A retry is in progress: its words ("Retrying (2/4) ...") stay on the row, as its line says them.
  retry?: boolean;
  /// A subagent's workflow progress ("1/3 agents"), live from the progress store (AgentLine.tsx).
  agent?: Subagent;
  progress?: string;
};

/// A folded lone subagent's progress after its current action, as its line says it. Per the hat-step
/// arm; undefined keeps the line's exact `latest` (the `exact` arm, and any line not running).
function agentStep(
  arm: HatStepArm,
  agent: Subagent,
  latest: string | undefined,
  status: string,
  className?: string,
): ReactNode | undefined {
  if (arm === "exact" || status !== "running") return undefined;
  if (arm === "quiet") return null;
  if (arm === "sampled") return latest ? <HatSampledSlot text={latest} className={className} /> : null;
  return <HatPhaseSlot phase={hatPhase(agent)} className={className} />;
}
function LoneProgress({ agent, fallback }: { agent: Subagent; fallback?: string }) {
  const progress = useAgentProgress(agent) ?? fallback;
  return progress ? <span className="acpmux-summary-meta acpmux-running-tray__stats">{progress}</span> : null;
}
function loneHeadOf(
  t: Translate,
  language: PaneLanguage,
  item: TrayItem,
  waiting: ReadonlySet<string>,
  showLatest: boolean,
  connectionQuiet: RetryQuiet,
): LoneHead {
  if (item.kind === "agent") {
    const status = subagentStatus(item.agent, waiting);
    const retry = retrying(item.agent) !== undefined;
    return {
      title: subagentTaskLabel(t, item.agent),
      latest:
        showLatest && status === "running" && !retry ? latestLine(t, item.agent, awaitsOwnWork(item.agent)) : undefined,
      status,
      state: subagentStateText(t, item.agent, waiting, connectionQuiet),
      time: agentTime(item.agent),
      retry,
      agent: item.agent,
      progress: subagentProgress(t, language, item.agent, { usage: false }).join(" · ") || undefined,
    };
  }
  if (item.kind === "command") {
    const status = commandStatus(item.command);
    return {
      title: sendLabel(t, item.command) ?? commandRead(t, item.command, undefined, currentCommandRules()).label,
      latest: showLatest && status === "running" ? trimRawCommand(item.command.command, ROW_WIDTH) : undefined,
      latestCode: true,
      status,
      state: t(STATUS_LABEL[status]),
      time: commandTime(item.command),
    };
  }
  if (item.kind === "turn")
    return {
      title: silentTurnName(t, item.turn),
      status: "done",
      state: t(STATUS_LABEL.done),
      time: <Elapsed since={item.turn.startedAt} until={item.turn.endedAt} />,
    };
  // The chat's retry, as its line reads it (retryState.ts `sessionRetry`): a failed turn acpmux
  // retries reads as retrying, never Failed.
  const phase = sessionRetry(item.session);
  const retry = phase.kind === "retrying" ? phase.retry : undefined;
  const status = retry ? "running" : SESSION_STATUS[item.session.state];
  return {
    title: item.session.title,
    latest: showLatest && status === "running" && !retry ? item.session.doing : undefined,
    status,
    state: retryWords(t, retry, sessionRetryKey(item.session.sessionId), connectionQuiet) ?? t(STATUS_LABEL[status]),
    retry: retry !== undefined,
  };
}

/// The first two names of `leading` (longest-running first, trayHeadOrder.ts), so a long list costs
/// no label per item.
function leadNames(t: Translate, leading: readonly TrayItem[]): readonly string[] {
  return leading.slice(0, 2).map((item) => itemName(t, item));
}

const NO_PARTS: readonly TrayHeadPart[] = [];
const NO_FACES: readonly HatFace[] = [];
/// How many names a kind's hover lists; the rest are a count.
const PART_NAMES = 8;

/// A command's stop, where it has one: only a registry process acpmux can stop (`stopId`).
function commandStop(
  command: BackgroundCommand,
  stopProcess: (processId: string) => Promise<unknown>,
): (() => Promise<unknown>) | undefined {
  const processId = stopId(command);
  return processId === undefined ? undefined : () => stopProcess(processId);
}

/// An item's name, as its line and the folded header name it.
function itemName(t: Translate, item: TrayItem): string {
  return item.kind === "agent"
    ? subagentTaskLabel(t, item.agent)
    : item.kind === "command"
      ? (sendLabel(t, item.command) ?? commandRead(t, item.command, undefined, currentCommandRules()).label)
      : item.kind === "turn"
        ? silentTurnName(t, item.turn)
        : item.session.title;
}

/// A silent turn's line (conversation/silentTurns.ts): what started it, as the transcript's
/// background-turn line names it ("Background update", "Scheduled check").
function silentTurnName(t: Translate, turn: SilentTurn): string {
  return turn.background ? backgroundTurnLabel(t, turn.background) : t("backgroundTurn.other");
}

/// The header's kinds (trayFoldHead.experiment.ts `kinds`): each kind's mark then its count, one gap
/// apart, the first mark in the lines' icon column (Leo, 2026-11-21: the open header's "1 message · 1
/// wait" "almost makes more sense to have at baseline", its icons "like before" to hover across).
/// Hovering a kind names what it counts; the names are read only on hover, never per tick.
function HeadKinds({
  t,
  parts,
  separator,
  chatHarness,
  tally,
  faces,
}: {
  t: Translate;
  parts: readonly TrayHeadPart[];
  /// The `tally` arm: each kind is its mark and number, a gap apart, no words between.
  tally: boolean;
  /// Between the kinds (trayKindLine.experiment.ts), so the header reads as the counts did.
  separator: string;
  chatHarness: string | undefined;
  /// One icon per subagent before the counts (HatFaces.tsx); the subagents kind then draws no mark.
  faces?: ReactNode;
}) {
  return (
    <span
      className="acpmux-summary-text acpmux-running-tray__title acpmux-running-tray__kinds"
      data-tally={tally || undefined}
    >
      {faces}
      {parts.map((part, index) => (
        // A kind and its separator are one unit, so a kind that does not fit drops whole onto the hidden
        // second line (subagents.css; Leo, 2026-11-22: "this should not be cutting off so harshly like this.
        // we basically never want that kinda stuff").
        <span key={part.key} className="acpmux-running-tray__kind-unit">
          {!tally && index > 0 && <span className="acpmux-running-tray__kind-sep">{separator}</span>}
          <HeadKind t={t} part={part} chatHarness={chatHarness} faced={faces !== undefined} tally={tally} />
        </span>
      ))}
    </span>
  );
}

function HeadKind({
  t,
  part,
  chatHarness,
  faced,
  tally,
}: {
  t: Translate;
  part: TrayHeadPart;
  chatHarness: string | undefined;
  /// The header draws each subagent's icon before the counts: this kind's mark and names list go.
  faced: boolean;
  /// The `tally` arm: the mark and the number only; the words are the hover's and a reader's.
  tally: boolean;
}) {
  const [names, setNames] = useState<string | undefined>(undefined);
  // Count changes at most once per dwell, as the step does: a burst of joins is one roll. The `tally`
  // arm's text is the number alone.
  const kindText = useDwell(tally ? String(part.items.length) : part.text, PHASE_DWELL_MS);
  // A subagent kind draws its first subagent's harness mark in its tone, as its line does (`tally`
  // arm: one kind per harness, so its own).
  const lead = part.items[0];
  const agent = part.key.startsWith("agents") && lead?.kind === "agent" ? lead.agent : undefined;
  // With faces drawn, the subagents kind is words only; each face names its subagent.
  const bare = faced && part.key === "agents";
  return (
    <span
      className="acpmux-running-tray__kind"
      data-kind={part.key}
      data-tone={part.tone}
      // tooltip-allow: the head draws the agents' marks only; the tooltip names them.
      title={bare ? undefined : names}
      aria-label={tally ? part.text : undefined}
      onPointerEnter={() => {
        if (bare || names !== undefined) return;
        const shown = part.items.slice(0, PART_NAMES).map((item) => itemName(t, item));
        const rest = part.items.length - shown.length;
        // The tally draws no words: its hover says what the number counts, then names them.
        setNames(
          [...(tally ? [part.text] : []), ...shown, ...(rest > 0 ? [t("tools.more", { n: rest })] : [])].join("\n"),
        );
      }}
    >
      {bare ? null : agent ? (
        <AgentIdentity
          className="acpmux-running-tray__stack-mark"
          harness={part.harness ?? agent.harness ?? chatHarness}
          tone={agentTone(agent.id)}
          size={ROW_ICON}
          fallback={part.icon}
          plain
          blankUnknown
        />
      ) : (
        <Icon name={part.icon} size={ROW_ICON} row />
      )}
      <Tick className="acpmux-running-tray__kind-text" text={kindText} steadyCounts />
    </span>
  );
}

/// A kind's mark in the `summary` header: a subagent kind its harness's plain logo, no session badge
/// (Leo, 2026-11-27: "there was a really dumb looking symbol in the top left of the composer hat");
/// its first subagent's tone still colors a fallback glyph. Other kinds draw their own icon.
function KindMark({ part, chatHarness }: { part: TrayHeadPart; chatHarness: string | undefined }) {
  const lead = part.items[0];
  const agent = part.key.startsWith("agents") && lead?.kind === "agent" ? lead.agent : undefined;
  return agent ? (
    <AgentIdentity
      className="acpmux-running-tray__stack-mark"
      harness={part.harness ?? agent.harness ?? chatHarness}
      tone={agentTone(agent.id)}
      size={ROW_ICON}
      fallback={part.icon}
      plain
      blankUnknown
    />
  ) : (
    <Icon name={part.icon} size={ROW_ICON} row />
  );
}

type HeadMark = { key: string; harness?: string; tone?: number; icon: string };
const NO_MARKS: readonly HeadMark[] = [];
/// How many lines' marks the header stacks; the counts after them say the rest.
const STACK_MARKS = 4;

/// The marks the `stack` arm shows: the first lines' own glyphs, running first, then ended. Agents
/// use harness logos; commands share one terminal mark. Computed on list change, never per tick.
function stackMarks(
  items: readonly TrayItem[],
  finished: readonly TrayItem[],
  chatHarness: string | undefined,
): readonly HeadMark[] {
  const marks: HeadMark[] = [];
  const hasCommands = items.some((item) => item.kind === "command") || finished.some((item) => item.kind === "command");
  const agentLimit = STACK_MARKS - (hasCommands ? 1 : 0);
  let agentsShown = 0;
  let commandsShown = false;
  const totalMarksItems = items.length + finished.length;
  for (let i = 0; i < totalMarksItems; i += 1) {
    const item = i < items.length ? items[i]! : finished[i - items.length]!;
    if (marks.length === STACK_MARKS) break;
    if (item.kind === "command") {
      if (commandsShown) continue;
      commandsShown = true;
    } else {
      if (agentsShown === agentLimit) continue;
      agentsShown += 1;
    }
    marks.push(
      item.kind === "agent"
        ? {
            key: itemKey(item),
            harness: item.agent.harness ?? chatHarness,
            tone: agentTone(item.agent.id),
            icon: SUBAGENT_FALLBACK,
          }
        : item.kind === "command"
          ? { key: "commands", icon: "terminal" }
          : item.kind === "turn"
            ? { key: "turns", icon: SILENT_TURN_ICON }
            : {
                key: itemKey(item),
                harness: item.session.harness,
                tone: agentTone(item.session.sessionId),
                icon: "agent.chat",
              },
    );
  }
  return marks;
}

/// The header's fixed mark for background work (trayHead.experiment.ts): a running ring, not the chat
/// bubble (reads as a message) nor the spinner (each working line keeps it).
const HEAD_ICON = "app.sample.runningagents";

const NO_ITEMS: readonly TrayItem[] = [];
const NO_ARRIVALS: ReadonlySet<string> = new Set();
/// A line leaving the open list: its last card and its place among the lines drawn then.
type Leaving = { readonly card: TrayCard; readonly index: number };
const NO_LEAVING: ReadonlyMap<string, Leaving> = new Map();
/// A line as the open list draws it: key, card, and whether it is leaving.
type DrawnCard = { readonly key: string; readonly card: TrayCard; readonly leaving: boolean };
const NO_DRAWN: readonly DrawnCard[] = [];
const NO_CARDS: readonly TrayCard[] = [];

/// The list's lines with leaving ones back in place, so neighbors stay put while it folds away. A key
/// in both (it came back) is drawn once, as itself.
function withLeaving(cards: readonly TrayCard[], leaving: ReadonlyMap<string, Leaving>): readonly DrawnCard[] {
  const out: DrawnCard[] = [];
  if (leaving.size === 0) {
    for (let i = 0; i < cards.length; i += 1) {
      const card = cards[i]!;
      out.push({ key: itemKey(card.item), card, leaving: false });
    }
    return out;
  }
  const present = new Set<string>();
  for (let i = 0; i < cards.length; i += 1) {
    const card = cards[i]!;
    const key = itemKey(card.item);
    present.add(key);
    out.push({ key, card, leaving: false });
  }
  const going: [string, Leaving][] = [];
  leaving.forEach((entry, key) => {
    if (!present.has(key)) going.push([key, entry]);
  });
  going.sort((a, b) => a[1].index - b[1].index);
  for (let i = 0; i < going.length; i += 1) {
    const [key, { card, index }] = going[i]!;
    out.splice(Math.min(index, out.length), 0, { key, card, leaving: true });
  }
  return out;
}

/// Focus a navigation key moved here (focusRingShown), which holds the hat; a click's focus does not.
function focusVisible(event: FocusEvent<HTMLElement>): boolean {
  try {
    return focusRingShown(event.target as Element);
  } catch {
    return false;
  }
}

/// One line of the open list. A joining line (`enters`) grows from 0 height fading in; a leaving one
/// keeps its node, `inert`, and folds to 0 fading out, both on the shared fold (conversation/fold.ts
/// `useFold`) so neighbors move on the same clock with no jump (Leo, 2026-11-07: "the things coming,
/// they shouldn't just, like, pop in, burst in, like, appear instantly, and, like, disappear
/// instantly"). When the fold ends (at once with no motion) it calls `gone` and unmounts. A line
/// returning mid-leave turns back from where it is drawn. The fold's animation is the only timer.
function TrayRow({
  rowKey,
  enters,
  leaving,
  entered,
  gone,
  finished,
  first,
  children,
}: {
  rowKey: string;
  enters: boolean;
  leaving: boolean;
  entered: (key: string) => void;
  gone: (key: string) => void;
  finished: boolean;
  first: boolean;
  children: ReactNode;
}) {
  // A joining line starts drawn shut, then opens before the first paint.
  const [shown, setShown] = useState(!enters);
  const [arrived] = useState(enters);
  useLayoutEffect(() => {
    if (shown) return;
    setShown(true);
    entered(rowKey);
  }, [shown, entered, rowKey]);
  const { present: foldPresent, ref: foldRef } = useFold(shown && !leaving, entranceMayRun);
  useLayoutEffect(() => {
    if (leaving && !foldPresent) gone(rowKey);
  }, [leaving, foldPresent, gone, rowKey]);
  return (
    <li
      data-finished={finished ? "" : undefined}
      data-first-finished={first || undefined}
      data-arrived={arrived || undefined}
      data-leaving={leaving || undefined}
      inert={leaving || undefined}
      aria-hidden={leaving || undefined}
    >
      {foldPresent && (
        <div ref={foldRef} className="acpmux-running-tray__row">
          {children}
        </div>
      )}
    </li>
  );
}
/// Max lines that rise in per update; a bigger burst just appears.
const ARRIVALS_PER_UPDATE = 3;
/// Shared entrance/fold gate: page shown, first frame passed, host motion on (shared/pageReveal.ts).
const entranceMayRun = () => entranceAllowed();

/// A command's run time, up to its end once ended. A running one ticks in its own leaf (Elapsed.tsx), not in the line or header.
function commandTime(command: BackgroundCommand): ReactNode {
  if (command.startedAt === undefined) return undefined;
  return <Elapsed since={command.startedAt} until={command.state === "running" ? undefined : command.endedAt} />;
}

/// A subagent's run time (subagentGroupModel.ts `elapsed`); one waiting on its own background work hasn't ended, so it keeps ticking in its own leaf (Elapsed.tsx).
/// None when unknown (`knownElapsed`): never "0s".
function agentTime(agent: Subagent): ReactNode {
  const live = ticking(agent);
  if (agent.startUnknown) return undefined;
  if (!live && agent.endedAt !== undefined && agent.endedAt - agent.startedAt < 1000) return undefined;
  return (
    <Elapsed
      since={agent.startedAt}
      until={live ? undefined : agent.endedAt}
      ended={!live && agent.endedAt === undefined}
    />
  );
}

/// A started chat's status: running, waiting on the person, failed, or done.
const SESSION_STATUS: Record<StartedSession["state"], SubagentStatus> = {
  running: "running",
  waiting: "waiting",
  failed: "failed",
  idle: "done",
};

/// A crown line's Resume (useResume.ts): just the button, in Stop's 24px slot; the state word says the rest.
function CrownResume({ agent, actions }: { agent: Subagent; actions: ResumeActions }) {
  const { button } = useResume(agent, actions);
  return button ?? null;
}
