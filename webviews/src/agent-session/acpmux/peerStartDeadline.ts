/// A new chat's start on another machine always ends: with a chat, a refusal or a deadline.
///
/// New Tab keeps its draft until the start answers (direct.ts `create`, `waitForTrust`), and stays
/// pending through a folder's Trust question so the answer sends the prompt once. Two starts on another
/// machine never answered, and the page showed its spinner without end:
///
/// - A start that names no folder. The machine makes a folder for that one chat, then asks whether it is
///   trusted. Trust names that folder; the retry makes another one and is asked again. No answer can
///   let that chat start, so its refusal is the start's answer (`trustAnswerable`). A question about
///   any other folder is the same question next time, and still waits for its answer.
/// - A request the machine never answers (a link that went quiet): the request has no timeout of its
///   own, so the start has a deadline (`startDeadlineMs`, `onStartDeadline`).

/// How long a start on a person's own machine may take before the page gives up. A loaded machine has
/// taken a minute and a half to give an agent session; the link adds its own time.
export const PEER_START_DEADLINE_MS = 120_000;
/// A Cloud machine may first have to wake or be made.
export const CLOUD_START_DEADLINE_MS = 600_000;

/// Whether a Trust answer can let this start through. A start here, or one in a folder the person
/// named, asks about that folder. A start on another machine with no folder may be asked about
/// `asked`, a folder the machine made for this one request: answering it changes nothing for the next
/// request, which gets another. Any other folder it asks about is the same one next time.
export function trustAnswerable(peer: string | undefined, cwd: string | undefined, asked: string | undefined): boolean {
  return !peer || Boolean(cwd) || !madeForOneRequest(asked);
}

/// A folder acpmux makes for one chat that names neither a folder nor itself: `session-` and 32 hex
/// digits, a name only acpmux makes (acpmux-placement device_chat.rs `session_chat_name`).
export function madeForOneRequest(folder: string | undefined): boolean {
  return folder !== undefined && /(^|[\\/])session-[0-9a-f]{32}[\\/]?$/.test(folder);
}

/// The deadline of one start request, or none: a start on this Mac is the harness switch's, which
/// shows the chat at once and reports its own failure.
export function startDeadlineMs(peer: string | undefined, cloud: boolean): number | undefined {
  if (!peer) return undefined;
  return cloud ? CLOUD_START_DEADLINE_MS : PEER_START_DEADLINE_MS;
}

export type StartTimers = {
  set: (run: () => void, ms: number) => unknown;
  clear: (timer: unknown) => void;
};

const clock: StartTimers = {
  set: (run, ms) => setTimeout(run, ms),
  clear: (timer) => clearTimeout(timer as ReturnType<typeof setTimeout>),
};

/// Runs `late` once if `request` has not answered `ms` from now. Only the request is timed: a start
/// waiting on the person's Trust answer has answered (it was refused), and waits as long as they take.
export function onStartDeadline(
  request: Promise<unknown>,
  ms: number | undefined,
  late: () => void,
  timers: StartTimers = clock,
): void {
  if (ms === undefined) return;
  let answered = false;
  const timer = timers.set(() => {
    if (!answered) late();
  }, ms);
  const disarm = () => {
    answered = true;
    timers.clear(timer);
  };
  request.then(disarm, disarm);
}
