// `agentPane.followUpMode` (Settings > Agent Chat > Follow-Up Messages): what Return and Send do with
// a message sent while an agent that steers is mid-turn. "steer" (the default, as always) takes it
// into the running turn and ⌘Return queues it for after the turn; "queue" holds it until the turn
// ends and ⌘Return steers it in, so the other key always does the other thing.
//
// When the person already has an unpaused follow-up queued behind the running turn (`queuedAhead`),
// or while the assistant is actively streaming reply text (`streamingReply`), plain Return, Send,
// and annotation sends queue behind the turn so they never shoot above an existing queued prompt
// or interrupt/split streaming LLM text; clicking Steer on the row or pressing ⌘Return in "queue"
// mode still steers explicitly.
//
// An agent that cannot steer queues on every key either way, and queueing off (queueing.ts) steers
// on every key either way. The composer only picks the steer flag of the send; acpmux then steers a
// prompt marked steer into the running turn and queues any other behind it.
import { commandWaitsForTurn } from "./cliOnlyCommands";
export type FollowUpMode = "steer" | "queue";

/// The host's value; anything else is the default, "steer".
export function readFollowUpMode(value: unknown): FollowUpMode {
  return value === "queue" ? "queue" : "steer";
}

export type FollowUpFacts = {
  /// Return would steer today: a turn runs, the agent steers, and there is something to send.
  returnSteers: boolean;
  /// Queueing is off, so every key steers.
  steersAlways: boolean;
  /// No turn shows yet, but the agent steers: a steer starts a turn when none runs.
  steersUnseen: boolean;
  /// The person already has an unpaused follow-up queued behind the running turn (`ownQueue`),
  /// so plain Return/Send queues FIFO behind it instead of steering ahead of it.
  queuedAhead?: boolean;
  /// The assistant is actively streaming reply text in the running turn, so plain Return/Send
  /// and annotation sends queue for after the turn instead of interrupting streaming text.
  streamingReply?: boolean;
};

type StreamingReplyRow = {
  kind: string;
  streaming?: boolean;
  textComplete?: boolean;
  inBackground?: unknown;
  steer?: string;
  text?: string;
};

/// Whether the running turn has a main-turn assistant reply actively streaming visible text.
export function hasStreamingReply(rows: readonly StreamingReplyRow[]): boolean {
  for (let i = rows.length - 1; i >= 0; i -= 1) {
    const row = rows[i]!;
    if (row.inBackground !== undefined) continue;
    if (row.kind === "assistant") {
      if (row.streaming === true && row.textComplete !== true) {
        if (row.text?.trim()) return true;
        continue;
      }
      return false;
    }
    if (row.kind === "turnSummary") return false;
    if (row.kind === "user" && row.steer !== "waiting") return false;
    if (row.kind === "activity") return false;
  }
  return false;
}

/// Whether Return (and Send, which does what Return does) holds the message for after the turn.
export function returnQueues(mode: FollowUpMode, facts: FollowUpFacts): boolean {
  return (
    (mode === "queue" || facts.queuedAhead === true || facts.streamingReply === true) &&
    facts.returnSteers &&
    !facts.steersAlways
  );
}

/// Whether ⌘Return steers the message into the running turn.
export function commandReturnSteers(mode: FollowUpMode, facts: FollowUpFacts): boolean {
  return facts.steersAlways || (mode === "queue" && facts.returnSteers);
}

/// Whether a Return sent before the chat's summary has arrived (e.g. a rapid follow-up while a new
/// chat is still starting) keeps steer intent: true in default steer mode or with queueing off,
/// false when Follow-Up Messages is explicitly set to Queue with queueing on.
export function steersBeforeSummary(mode: FollowUpMode, queueing: boolean): boolean {
  return mode !== "queue" || !queueing;
}

export type DeferredSteerTarget = {
  steering?: boolean;
  harness?: string;
  commands?: readonly { name: string; source?: string; action?: string }[];
};

/// Resolves a saved steer intent once a starting or deferred send is ready to go to acpmux: drops
/// steering when the started session cannot steer (`steering === false`) or when the prompt turns
/// out to be one of the started agent's own slash commands (e.g. Claude's `/compact` or `/loop`,
/// which must queue for its own turn instead of becoming an unread steer).
export function resolveDeferredSteer(
  steerIntent: boolean,
  prompt: string,
  target: DeferredSteerTarget | undefined,
): boolean {
  return steerIntent && target?.steering !== false && !commandWaitsForTurn(prompt, target?.harness, target?.commands);
}

/// Every way the composer sends a draft. Each one's steer flag is decided here, and only here:
/// - `return`: Return, and Send (the button does what Return does);
/// - `commandReturn`: ⌘Return, the other choice;
/// - `menuQueue`: Send's menu's Queue for later, offered only while Return steers (sendMenuModel.ts);
/// - `menuSteer`: Send's menu's Steer now, offered only while Return queues and ⌘Return steers (sendMenuModel.ts);
/// - `quickOpen`: the Quick Composer's ⌘Return, which sends and opens the chat's window.
export type SendKey = "return" | "commandReturn" | "menuQueue" | "menuSteer" | "quickOpen";

/// The steer flag each gesture sends with. acpmux steers a prompt marked steer into the running
/// turn (or starts one when none runs) and queues any other behind it.
export function followUpSteers(key: SendKey, mode: FollowUpMode, facts: FollowUpFacts): boolean {
  switch (key) {
    case "return": {
      const queues =
        returnQueues(mode, facts) ||
        ((facts.queuedAhead === true || facts.streamingReply === true) && !facts.steersAlways);
      return !queues && (facts.steersAlways || facts.returnSteers || facts.steersUnseen);
    }
    case "commandReturn":
      return commandReturnSteers(mode, facts);
    case "menuQueue":
      // Queue for later queues, unless queueing is off: then nothing new waits.
      return facts.steersAlways;
    case "menuSteer":
      // Steer now steers into the running turn (same as ⌘Return in queue mode).
      return facts.steersAlways || facts.returnSteers || facts.steersUnseen;
    case "quickOpen":
      // The window opens on the chat: what is sent steers only where Return could not hold it.
      return facts.steersAlways || facts.steersUnseen;
  }
}
