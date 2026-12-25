// The room under the transcript's last row: one number, one owner (transcript-motion-model.md, model
// rule 9 and step 8: "One room number for the space under the last row, animated on the list's
// clock"). VirtualTranscript's placement pass supplies the inputs and draws the result; nothing else adds room.
//
// Terms combined:
// - `trayHold`: what the reader opened or folded in the tray (over the rows' foot), plus room the tray gave up on its own, kept under the rows;
// - `cardHold`: overlay composer growth where the view follows but cannot lift;
// - `noticeHold`: a notice taller than the rest gap, or one that left;
// - `lifted`: composer growth drawn as lift instead of room;
// - `heldRoom`: room held while scrolled up, or kept for a reader who came back;
// - `floor`: the end a followed view keeps for a sent prompt whose queue card left;
// - `foldRoom`: the end a collapse near the end keeps, so the offset never clamps;
// - `newerRoom`: room for newer history a far-scrolled reader let go of (newerReserve.ts);
// - `tailHold`: what the running turn's rows gave back by drawing shorter.
// No room is held for a sent prompt: a send keeps earlier chat in view (issue 51841), unless `sendTop` is on (off by default).
//
// One release rule (`rowsMoved`): a changed card, tray or notice gives back or takes room in the pass whose rows move anyway, on the same clock. Jump to latest and the wheel past the end take it at once (VirtualTranscript `takeRoom`, `giveTrayRoom`) by moving the bases. Pure: no DOM, refs or clock.

/// What a reader who scrolled up and came back keeps under the last row (VirtualTranscript
/// `heldRoom.reader`). `followed`: last pass followed the latest row. `left`: the reader's input let it go since.
/// `kept`: room kept for the newest prompt; `kept.end` is where it ends, measured from the top of
/// that prompt (`tail`), so rows under the prompt fill the room instead of pushing it down.
export type ReaderRoom = {
  followed: boolean;
  left?: true;
  kept?: { room: number; prompt: string | undefined; end: number };
};

/// The room a pass held, and the reader's part of it.
export type HeldRoom = { room: number; reader: ReaderRoom };

/// Rows grew by more than this: they move anyway, and the stack's holds go.
export const ROWS_MOVED_PX = 0.5;

/// The running turn's tail as last drawn (`tailHold`): its prompt, the rows' height from the
/// prompt's top to their end, and the room held for what the tail gave back.
export type TailBase = { prompt: string; tail: number; hold: number };

/// The heights the room last took for each part of the stack (what each hold is measured from).
/// Written back from `RoomUnder.next` after each commit.
export type RoomBases = {
  /// The tray's height the room was last given.
  tray: number;
  /// The reader opened or folded something in the tray; the room has not taken it yet.
  trayToggled: boolean;
  /// The overlay composer card's height the room last took.
  card: number;
  /// The composer card height the room was last made for while lifting (its rest).
  cardRest: number;
  /// The notices' height the room last took.
  notice: number;
};

export type RoomUnderInput = {
  following: boolean;
  sessionSwitched: boolean;
  /// The chat opened at its latest row (VirtualTranscript `didOpenAtLatest`) as of the last pass.
  openedAtLatest: boolean;
  overlayDock: boolean;
  /// The bottom stack's height over the view's foot (0: docked in flow).
  dockSpace: number;
  /// The stack's room under the last row with the rest gap (model.ts `restRoom`).
  dockRoom: number;
  dockTray: number;
  dockCard: number;
  dockNotice: number;
  /// The rest gap's extra over the stack (VirtualTranscript `restExtra`).
  restExtra: number;
  /// Room the saved copy's bottom stack took that the live one lacks (VirtualTranscript `copyDock`);
  /// 0 once acpmux's state is here. Held as room so the swap moves no row: a gap, never a cover.
  copyDock?: number;
  /// The last row is the running turn's live line.
  lineLast: boolean;
  /// The rows' own growth since the last pass (room taken or given above them is none).
  rowsGrew: number;
  /// The rows' laid-out height (with room above them for older history).
  rowsHeight: number;
  /// What lies over the rows: the thread's top padding, top inset, tail gap.
  over: number;
  /// The scroller's height.
  height: number;
  /// The content end held for a sent prompt (`floorEnd`), 0 for none.
  floor: number;
  /// The lift the last pass drew.
  liftedBefore: number;
  /// The scroller's follow deadband.
  deadband: number;
  held: HeldRoom;
  /// The newest prompt's row id while following (`kept` is for its turn).
  prompt: string | undefined;
  /// Rows' height from the newest prompt's top to their end (`roomUnderRows`' `tail`); read only
  /// while room is held or kept. Absent: kept room stays fixed.
  promptTail?: () => number;
  /// A turn's end fold plays from this pass (`roomUnderRows` `folding`).
  folding?: boolean;
  /// Room that puts the newest prompt this view sent at the view's top while following (Settings
  /// `agentPane.display.sendScrollsToTop`, off by default). Absent: none. Read only while following.
  sendTop?: () => number;
  /// The content end a collapse keeps (foldAnchor.ts `foldRoomFor`), 0 for none.
  foldRoom: number;
  /// Room under the rows for newer history let go of (conversation/newerReserve.ts), 0 for none.
  newerRoom?: number;
  /// A scrollbar drag's held height; wins while it holds.
  dragged?: number;
  bases: RoomBases;
  /// A turn runs in the chat (`tailHold` grows only then, and the tray's own shrink keeps its room only then).
  running?: boolean;
  /// The last pass's tail (`tailHold`), undefined for none.
  tailBase?: TailBase;
  /// A disclosure fold is active (`foldAnchor` or `bottomStackFold`): suppresses `rowsMoved` / `released`
  /// so toggling a disclosure never abruptly releases dock holds (`trayHold`, `cardHold`, `noticeHold`).
  folding?: boolean;
};

export type RoomUnder = {
  /// The one number: the room under the last row this pass.
  room: number;
  /// The content's total height: rows plus room, or what a held end (floor, fold) or scrollbar drag keeps.
  total: number;
  /// The content's end with rows and room, with nothing held.
  rowsEnd: number;
  /// The rows' end with the room (`total` before floor and fold).
  rowsHeight: number;
  /// The content's end with all of the stack's height as room, unlifted.
  atDock: number;
  /// Composer growth drawn as lift instead of room, and where rows draw versus lay out (negative: up).
  lifted: number;
  lift: number;
  /// Whether the view lifts with the card this pass.
  lifting: boolean;
  trayHold: number;
  cardHold: number;
  noticeHold: number;
  /// The rows moved this pass: the stack's holds are given back (`rowsMoved`).
  released: boolean;
  /// Room kept for the reader who came back down (`ReaderRoom.kept`).
  kept: ReaderRoom["kept"];
  /// Room held under the last row for what the running turn's rows gave back (`tailHold`).
  tailHold: number;
  /// What the next pass reads: the room held (composer growth included, room again once the view
  /// stops following) and the bases each hold is measured from.
  next: {
    heldRoom: number;
    bases: Omit<RoomBases, "cardRest" | "trayToggled">;
    trayTaken: boolean;
    tail: TailBase | undefined;
  };
};

/// Room held under the last row for what the running turn's rows gave back (issue 66758: "the
/// transcript keeps shifting up and down" while an agent works). A followed view shows the rows' end, so a
/// tail row drawing shorter (a Thinking block folding, a live line giving way, a long prompt measured shorter)
/// pulled everything down, and the next growth pulled it back up. While the turn runs, what the tail (rows from
/// the newest prompt's top to their end) gives back stays as room, and growing rows fill it first. Rows above
/// the prompt hold nothing: they keep their own anchor. Kept until rows fill it, the next prompt, another chat,
/// or the view stops following; scrolled up, `heldRoom` keeps it. The turn's end adds none (its fold keeps its own room).
export function tailHoldFor(
  input: Pick<RoomUnderInput, "following" | "sessionSwitched" | "openedAtLatest" | "prompt" | "running" | "folding">,
  base: TailBase | undefined,
  tail: number | undefined,
): { hold: number; next: TailBase | undefined } {
  if (!input.following || input.sessionSwitched || !input.openedAtLatest || input.prompt === undefined) {
    return { hold: 0, next: undefined };
  }
  if (tail === undefined || !Number.isFinite(tail)) return { hold: 0, next: undefined };
  const same = base !== undefined && base.prompt === input.prompt;
  const change = same ? tail - base.tail : 0;
  // A disclosure fold (`input.folding`) is the reader's own toggle, never a streaming shrink: holding what it
  // gave back turns an explicit collapse at the bottom into blank room and defeats `bottomStackFold`.
  const gave = change < -ROWS_MOVED_PX && input.running === true && !input.folding ? -change : 0;
  const grew = change > ROWS_MOVED_PX ? change : 0;
  const hold = same ? Math.max(0, base.hold + gave - grew) : 0;
  return { hold, next: { prompt: input.prompt, tail, hold } };
}

/// Blank room a hold keeps under the last row this pass: what the running turn's rows gave back
/// (`tailHold`), and the room a tray line or notice left on its own (their negative holds). Each absorbs
/// a shrink that growth refills at once (issue 66758), and goes once the view is still for
/// HELD_ROOM_QUIET_MS (VirtualTranscript `giveHeldRoomBack`): kept for the turn, it piled up while the
/// turn waited on the model and messages came and went (Leo, 2026-11-30: "there's a super awkward jumpy
/// increase in bottom space in these situtaions it just keeps making extraneous space").
export function heldBlank(under: Pick<RoomUnder, "tailHold" | "trayHold" | "noticeHold">): number {
  return Math.max(0, under.tailHold) + Math.max(0, -under.trayHold) + Math.max(0, -under.noticeHold);
}

/// How long rows and stack stay still before held blank room goes (`heldBlank`): past a tool row's
/// swap for its result and a Thinking block's fold into the next call, short of a turn waiting.
export const HELD_ROOM_QUIET_MS = 600;

/// The one release rule: rows grew in a pass after the chat opened at its latest row, in the chat
/// drawn last. Holds the stack keeps let go in that pass.
export function rowsMoved(
  input: Pick<RoomUnderInput, "openedAtLatest" | "sessionSwitched" | "rowsGrew" | "folding">,
): boolean {
  return input.openedAtLatest && !input.sessionSwitched && !input.folding && input.rowsGrew > ROWS_MOVED_PX;
}

/// Room under the last row this pass, and what of it is kept for the reader (`heldRoom.reader`):
/// followed, the stack's room (`followedRoom`), or more if the reader came back to room held while scrolled up; scrolled up, the room held.
/// Kept room is space the rows already had, so arriving rows fill it: its end stays where drawn (`end`,
/// from the prompt's top) and each row takes its height out of it, so nothing visible moves; once rows
/// reach the stack's room it is gone. As a fixed height it lingered under the live line all turn (Leo,
/// 2026-11-22: "for some reason there's also a ton of space at the bottom? idk if it was
/// accounting maybe for tool calls in a long steered with attachment situation").
/// `tail`: rows' height from the newest prompt's top (whole content without one) to their end.
export function roomUnderRows(
  { room: held, reader }: HeldRoom,
  pass: {
    following: boolean;
    sessionSwitched: boolean;
    followedRoom: number;
    prompt: string | undefined;
    /// Read only while room is held or kept.
    tail?: () => number;
    /// A turn's end fold plays from this pass (VirtualTranscript `turnEndCapture`): the rows move anyway,
    /// so the room kept for the reader goes in that motion and the newest row rests the rest gap over the
    /// stack again. Kept on, a tray that left while the reader was scrolled up stayed as room under the
    /// reply once the work had folded (agent-pane-turn-end-at-latest, the tray case: 34 px over the rest gap).
    folding?: boolean;
  },
): { room: number; kept: ReaderRoom["kept"] } {
  if (pass.sessionSwitched) return { room: pass.followedRoom, kept: undefined };
  if (!pass.following) return { room: held, kept: undefined };
  if (pass.folding) return { room: pass.followedRoom, kept: undefined };
  const fresh = !reader.followed && reader.left === true && held > pass.followedRoom + 0.5;
  const carried = reader.followed && reader.kept !== undefined && reader.kept.prompt === pass.prompt;
  if (!fresh && !carried) return { room: pass.followedRoom, kept: undefined };
  const tail = pass.tail ? pass.tail() : 0;
  const end = fresh ? tail + held : reader.kept!.end;
  const left = Number.isFinite(end - tail) ? end - tail : 0;
  // Filled to the stack's room: nothing kept.
  // Otherwise the stack's room as is, below zero too (what an opened tray lies over, `trayHold`).
  if (left <= pass.followedRoom + 0.5) return { room: pass.followedRoom, kept: undefined };
  return { room: left, kept: { room: left, prompt: pass.prompt, end } };
}

/// The end a followed view keeps for a sent prompt whose queue card left (`floor`), 0 for none.
/// `kept`: the hold applies (following, prompt or working reply kept, same width and chat).
/// `queueEnd`: last pass's end over the new view when a queue card left and the foot dropped.
/// Rows that got shorter bring the end up (`rowsBefore` vs `rows`): the room held is the stack's, never the rows'.
export function floorEnd(input: {
  kept: boolean;
  height: number;
  rowsBefore: number;
  rows: number;
  queueEnd?: number;
}): number {
  if (!input.kept) return 0;
  const shrank = Math.max(0, input.rowsBefore - input.rows);
  const end = input.queueEnd === undefined ? input.height : Math.max(input.height, input.queueEnd);
  return end - shrank;
}

/// What of the stack's parts the room has not taken this pass: a positive hold lies over the rows' foot, a
/// negative one stays under them as room. `trayBase`: the tray height the room has taken. `lifting`: the
/// view draws the composer card's growth as lift (`roomUnder`), so the card holds none.
export type StackHolds = { trayHold: number; trayBase: number; cardHold: number; noticeHold: number; copyHold: number };

export type StackHoldsInput = Pick<
  RoomUnderInput,
  | "following"
  | "sessionSwitched"
  | "openedAtLatest"
  | "overlayDock"
  | "dockSpace"
  | "dockTray"
  | "dockCard"
  | "dockNotice"
  | "restExtra"
  | "copyDock"
  | "lineLast"
  | "rowsGrew"
  | "bases"
  | "running"
  | "folding"
>;

/// The stack's holds (`trayHold`, `cardHold`, `noticeHold`, `copyHold`): the one rule of both lists
/// (`roomUnder` here, list/listStackRoom.ts for the anchored list).
export function stackHolds(input: StackHoldsInput, lifting: boolean): StackHolds {
  const { following, sessionSwitched, openedAtLatest, dockSpace, dockTray, dockCard, dockNotice, bases } = input;
  const released = rowsMoved(input);
  // The tray: what the reader opened or folded lies over the rows' foot until the rows move.
  // The tray's own shrink (a background command's line that left, the hat going once nothing runs)
  // moves no row either (issue 66758: "the transcript keeps shifting up and down" while an agent
  // works and its background commands come and go): the room it took stays under the last row, as a
  // notice's that left does, until the rows move anyway (they grew: the room fills as they come) or
  // Jump to latest takes it. The next line that joins comes back into that room, so a hat that comes
  // and goes over a running turn moves the rows once, when it first grows, not on every change.
  // Only while the turn runs: at its end the tray's running lines go as the end fold closes the work
  // it takes away, and a room kept then was let go a frame or two later, so the rows rose and dropped
  // back (chat-flow-shift-budget's background flow, `follow reversed` at "turn ends").
  const ownShrink = input.running === true && !bases.trayToggled && dockTray < bases.tray - 0.5;
  const heldBase =
    sessionSwitched || !following || dockSpace <= 0 || (!bases.trayToggled && !ownShrink)
      ? dockTray
      : released
        ? dockTray - Math.min(0, dockTray - bases.tray + input.rowsGrew)
        : bases.tray;
  // Never over the running turn's live line: at most half its rest gap. Never under the rows either: a
  // fold of a list whose room was already taken gives it back as it closes, so rows come down on the
  // fold's frames and rest on the hat. Held, it left blank room under the last row until rows grew,
  // hiding the transcript's end over the hat's one line (Leo, ask-31a1e4b192, 2026-11-27: "this isn't great").
  // Exception: the tray's own shrink keeps its room (a negative hold).
  const trayBase =
    ownShrink && heldBase > dockTray
      ? heldBase
      : Math.min(dockTray, input.lineLast ? Math.max(heldBase, dockTray - input.restExtra / 2) : heldBase);
  const trayHold = Math.min(dockSpace, dockTray - trayBase);
  // Overlay card growth where the view follows but cannot lift, until rows move.
  const cardHolds =
    !lifting && input.overlayDock && following && !sessionSwitched && openedAtLatest && dockSpace > 0 && bases.card > 0;
  const cardHold =
    cardHolds && !released ? Math.max(0, Math.min(dockSpace - Math.max(0, trayHold), dockCard - bases.card)) : 0;
  // A taller notice lies over the newest row's foot within what the stack leaves; a departed one keeps
  // its room (a negative hold) until rows move. Another chat starts with none taken.
  const noticeHeldAt = sessionSwitched ? 0 : bases.notice;
  const noticeHold =
    dockSpace <= 0 || !following
      ? 0
      : dockNotice >= noticeHeldAt
        ? Math.min(dockNotice - noticeHeldAt, Math.max(0, dockSpace - Math.max(0, trayHold) - cardHold))
        : released
          ? 0
          : dockNotice - noticeHeldAt;
  const copyHold =
    (input.copyDock ?? 0) > 0 && dockSpace > 0 && following
      ? Math.max(0, (input.copyDock ?? 0) - (dockSpace - noticeHold))
      : 0;
  return { trayHold, trayBase, cardHold, noticeHold, copyHold };
}

export function roomUnder(input: RoomUnderInput): RoomUnder {
  const { following, sessionSwitched, openedAtLatest, dockSpace, dockCard, dockNotice, bases } = input;
  const released = rowsMoved(input);
  // The composer card's growth since the view began following, drawn as lift.
  const lifting =
    following && !sessionSwitched && openedAtLatest && dockSpace > 0 && dockCard > 0 && bases.cardRest > 0;
  const grown = lifting ? Math.min(dockSpace, dockCard - bases.cardRest) : 0;
  const { trayHold, trayBase, cardHold, noticeHold, copyHold } = stackHolds(input, lifting);
  const holds = trayHold + cardHold + noticeHold - copyHold;
  const rowsAtDock = input.rowsHeight + input.over + input.dockRoom - holds;
  const atDock = Math.max(input.floor, rowsAtDock);
  // A grown card is drawn up by at most what the offset can take back; a floor reaching past the rows
  // already covers the card, so the lift stays as it was.
  const floorHolds = input.floor > rowsAtDock;
  const lifted =
    grown > 0
      ? Math.max(
          0,
          Math.min(
            grown,
            Math.round(atDock - input.height - input.deadband - 1),
            floorHolds ? input.liftedBefore : grown,
          ),
        )
      : grown;
  // Rows' give-back stays under the last row (`tailHoldFor`). Read only while a prompt is kept and
  // following, so a scrolled-up pass reads no tail.
  const tailNow =
    following && !sessionSwitched && input.prompt !== undefined && input.promptTail ? input.promptTail() : undefined;
  const tail = tailHoldFor(input, input.tailBase, tailNow);
  const followedRoom = input.dockRoom - lifted - holds + tail.hold;
  const rowsRoom = roomUnderRows(input.held, {
    following,
    sessionSwitched,
    followedRoom,
    prompt: input.prompt,
    tail: input.promptTail,
    folding: input.folding,
  });
  // Opt-in sent prompt at the view's top: room so the followed view's top is the prompt's, filled as
  // the reply comes; once the reply is taller, the stack's room as before.
  const sendTop = following && !sessionSwitched && input.sendTop ? input.sendTop() : 0;
  const room = Math.max(rowsRoom.room, Number.isFinite(sendTop) ? sendTop : 0);
  const kept = rowsRoom.kept;
  const rowsHeight = input.rowsHeight + input.over + room + (input.newerRoom ?? 0);
  const rowsEnd = Math.max(input.floor - lifted, rowsHeight);
  const keptEnd = sessionSwitched ? 0 : input.foldRoom;
  const total = input.dragged ?? Math.max(rowsEnd, keptEnd);
  // Where rows draw versus lay out: the followed offset of this layout against the unlifted one's.
  // Negative draws up, positive down. Lift only moves rows with the card's change (up if it grew, down
  // if it shrank); other height, like `sendTop`'s room, is not the card's. A send from a raised
  // composer (six-line draft) read that room as lift before the emptied card was measured, drawing
  // every row 12 px low for one frame (Leo, 2026-11-11: "when there's a composer thing raised then it
  // gets sent ... if you look at the tnimation for when things get sent: it's not good"; agent-pane-send-raised).
  const offsetLift = lifted ? Math.round(Math.max(0, total - input.height) - Math.max(0, atDock - input.height)) : 0;
  const lift = lifted > 0 ? Math.min(0, offsetLift) : Math.max(0, offsetLift);
  return {
    room,
    total,
    rowsEnd,
    rowsHeight,
    atDock,
    lifted,
    lift,
    lifting,
    trayHold,
    cardHold,
    noticeHold,
    released,
    kept,
    tailHold: tail.hold,
    next: {
      // A hold for a departed line is room the rows still have: it stays once scrolled up.
      heldRoom: room + lifted + cardHold + Math.max(0, noticeHold),
      bases: { tray: trayBase, card: dockCard - cardHold, notice: dockNotice - noticeHold },
      // The tray's toggle is spent: the room holds none of it, and rows moved or the view let go.
      trayTaken: Math.abs(trayHold) <= 0.5 && (released || !following || sessionSwitched),
      tail: tail.next,
    },
  };
}
