/// Outcome of the X's take-back of a waiting steer: `back` (text returned to the composer), `refused`
/// (acpmux kept it: agent already took it, or harness cannot drop one), `failed` (RPC error,
/// attachments not read yet; X may be retried).
export type TakeBack = "back" | "refused" | "failed";

/// The sent prompt row's Retry and Fork (UserBubble.tsx), null where not offered, passed to a
/// waiting steer's queue row so both draw the same buttons (PendingSteer.tsx).
export type QueuedActions = { retry?: ReactNode; fork?: ReactNode };

// Turn footer and edited-files card actions that reach past the transcript. A context, so changes
// in acpmux support or hunk decisions reach memoized rows without changing their versions.
import type { AnswerBlock } from "../subagents/restart";
import { createContext, type ReactNode } from "react";
import { agentName } from "../agents";
import type { FailureRoute } from "../failureCopy";
import type { HunkReview } from "../changes/hunkReview";
import type { AccessOffer } from "../accessOffer";
import type { GitHubConnectOffer } from "./githubConnect";
import type { HarnessHealth } from "../harnessHealthNoticeModel";
import type { AcpmuxRow, AcpmuxSnapshot } from "../model";
import type { Subagent } from "../subagents/subagentFold";
import type { RetryNote, RetryTarget } from "../subagents/retryState";
import type { MessageBranch } from "./branches";
import type { SlashCommand } from "../slashCommands";
import type { RetryModel } from "./retryModelSections";
import type { QueuedMessageActionsValue } from "./QueuedMessageCard";

export type TurnActions = {
  /// Rewind to before this turn (MessageActions.tsx RewindButton): `ready` is the prompt row ids whose
  /// turn has a Cloud checkpoint taken before it; `before` restores it, settling with the seconds taken.
  /// Absent for non-Cloud chats or hosts without rewind (App.tsx `cloudTurnRewind`).
  rewind?: { ready: ReadonlySet<string>; before(rowId: string): Promise<{ seconds: number }> };
  /// Fork through the turn whose summary event is `throughSeq`; absent when acpmux serves no forks.
  fork?: (throughSeq: number) => void;
  /// The latest completed turn (`latestForkSeq`), the only fork target unless `forkAny`.
  forkSeq?: number;
  /// Each answered prompt's own turn (`promptTurns`): its bubble's Fork goes through it.
  promptTurns?: ReadonlyMap<string, number>;
  /// Every completed turn forks (`forksAnyTurn`): acpmux forks Claude or Codex chats through any (cx-yqiv, cx-a7r).
  forkAny?: boolean;
  /// Edit and resend (cx-ncc.60): editable prompts with the turn each edit forks through
  /// (`editableTurns`), and the send that forks there with the edited text.
  edit?: {
    seqs: ReadonlyMap<string, number>;
    send: (rowId: string, throughSeq: number, text: string) => Promise<boolean>;
  };
  /// Prompt versions (cx-ncc.61): prompts an edit replaced or made, with sibling chats, and the open
  /// that shows one in this pane.
  branches?: {
    of: ReadonlyMap<string, MessageBranch>;
    running?: ReadonlySet<string>;
    open: (sessionId: string) => void;
  };
  /// Data URL of image `id` a prompt sent (its `images`); undefined when acpmux has none.
  promptImage?: (id: string) => Promise<string | undefined>;
  /// Send a turn's prompt again (last turn's Retry), keeping attachments. May settle with whether it
  /// went (never rejects): only `false` makes a failed turn's card say Retry could not run (errorRecovery.ts).
  retry?: (rowId: string, prompt: string) => unknown;
  /// A successful footer can offer Send prompt again in its More menu.
  canSendPromptAgain?: boolean;
  /// A failed last turn's Retry (turnRetry.ts): acpmux's turn retry of the row's chat, else `retry`
  /// where the turn has a prompt. Settles with the note a refusal leaves on the failure's card.
  retryFailed?: (rowId: string | undefined, prompt: string | undefined) => Promise<RetryNote | undefined>;
  /// Retry with another model (cx-ncc.62): the harness's models, the current one, and the retry that
  /// switches to the picked model and resends.
  retryWith?: {
    /// `release`: the release an alias runs, if the harness named it (retryModelSections.ts).
    models: readonly RetryModel[];
    current?: string;
    /// Harness name and curated top models (topModels/): listed in composer picker order, the rest under More models.
    harness?: string;
    top?: readonly string[];
    retry: (rowId: string, prompt: string, model: string) => void;
  };
  /// A failed turn's text-based recovery. Interrupted turns resume via the composer; Codex uses an
  /// empty-input continuation.
  resume?: () => Promise<void>;
  /// Answer a tagged ask (NextStepCard.tsx) via the composer's send path, so it shows as the reader's
  /// prompt and starts the next turn. Absent where the pane cannot send; the card then draws no buttons.
  answer?: (text: string) => Promise<void>;
  /// Why `answer` is absent (subagents/restart.ts `answerBlock`): the card says it in its last row.
  answerBlock?: AnswerBlock;
  /// The chat's agent name (agents.ts `agentName`); answers quote the ask under it (nextStepAsk.ts `answerPrompt`).
  asker?: string;
  /// Scroll to and open call `toolCallId`'s row, opening its fold and run (App.tsx `showToolRow`), for a
  /// TurnWaterfall.tsx bar. `startedAt` disambiguates reused ids. False when no loaded row holds it.
  showCall?: (toolCallId: string, startedAt?: number) => boolean;
  /// A waiting tagged-ask card takes the composer's ⌘↩ on an empty prompt like the recap card's yes
  /// (Composer.tsx `onEmptyCommandReturn`), keeping composer rules: never in the Quick Composer, shell
  /// mode or a running turn. Returns a release that clears it only while still this card's.
  nextStepKey?: (fire: () => void) => () => void;
  /// Compact (a context-full failure's action): sends the harness's `/compact` through the composer's
  /// send path. Only where the agent lists `compact` among its slash commands.
  compact?: () => Promise<void>;
  /// Restart on a subagent's end line (subagents/restart.ts): reruns it with its prompt.
  restartSubagent?: (agent: Subagent) => void;
  /// Retry on a failed subagent's or sub-session's row (subagents/retryState.ts `runRetry`); settles
  /// with the note a refusal leaves on the row.
  retryAgent?: (agent: RetryTarget) => Promise<RetryNote | undefined>;
  /// Capabilities acpmux named (retryState.ts `retryActionOf`): which Retry a row offers.
  retryCapabilities?: ReadonlySet<string>;
  /// Resume on a stopped subagent's row (subagents/resumeState.ts `runResume`): acpmux restarts it from
  /// its transcript and brief; settles with the note a refusal leaves on the row.
  resumeAgent?: (agent: Subagent) => Promise<RetryNote | undefined>;
  /// Re-run the harness's declared login command after an authentication failure.
  reauthenticate?: () => void;
  openClaudeCloudSettings?: () => void;
  transferCloudCredentials?: (rowId: string, prompt: string, automatic?: boolean) => Promise<void>;
  /// A Cloud chat's agent signs in on its own machine (cloudAgentLogin.ts): its own login or a saved
  /// API key, never this Mac's. Absent where acpmux lacks `agent_login`.
  cloudSignIn?: import("../cloudAgentLogin").CloudSignIn;
  /// For a local chat whose built-in Claude Code or Codex is signed out: Use an API key saves one where
  /// the agent reads it (cloudAgentLogin.ts `localApiKeyLogin`). Absent for Cloud chats.
  apiKeySignIn?: import("../cloudAgentLogin").CloudSignIn;
  /// Who serves this chat's turns, for failure copy (cx-w10a): harness profile display name and id.
  route?: FailureRoute;
  /// Display name for a historical turn's harness profile id (when it differs from `route.harness`).
  harnessName?: (harness: string) => string | undefined;
  /// Opens the model and harness picker (a failure's "Switch model" action).
  switchModel?: () => void;
  /// Add Credits… on a turn the cmux model router refused for lack of a plan or credits
  /// (accessOffer.ts, failureCopy.ts `needs-credits`); runs on the person's click.
  access?: AccessOffer;
  /// Connect GitHub when a turn's GitHub call found no connection (githubConnect.ts,
  /// GitHubConnectCard.tsx): `accounts.githubConnect` with the repository and chat link, then Continue.
  /// Absent where the pane cannot send.
  githubConnect?: GitHubConnectOffer;
  /// What another agent's waiting message's ⋯ menu does (conversation/QueuedMessageCard.tsx);
  /// undefined while the chat is not connected.
  queuedMessages?: () => QueuedMessageActionsValue | undefined;
  /// The X beside an unread steer: takes it back into the composer (PendingSteer.tsx `takeBackSteer`).
  unsteer?: (row: AcpmuxRow) => Promise<TakeBack>;
  /// The changes view's hunk decisions; a card's Undo requests its turn's hunks through it so the view shows them too.
  review?: HunkReview;
};

export const TurnActionsContext = createContext<TurnActions>({});

/// The route that ran a turn: the chat's current route when the turn ran on the same harness (or
/// named none), else a route for the turn's own harness so a copied failure from before a
/// cross-harness fork or failover names that harness rather than the chat's new one.
export function failureRouteForTurn(
  route: FailureRoute | undefined,
  turnHarness: string | undefined,
  harnessName?: (harness: string) => string | undefined,
): FailureRoute | undefined {
  if (!turnHarness || turnHarness === route?.harness) return route;
  return {
    ...route,
    harness: turnHarness,
    name: harnessName?.(turnHarness) ?? agentName(turnHarness),
  };
}

/// The transcript's one Retry target (turns.ts retryTargetIn), provided by VirtualTranscript (App.tsx).
/// Unset where a footer or prompt draws alone (test, gallery): a footer offering Retry draws it; a
/// prompt draws none outside the Messages view.
export const RetryTargetContext = createContext<{ promptId?: string; footerId?: string } | undefined>(undefined);

/// Text continuation for harnesses without empty-input resume and for failed-turn recovery.
/// l10n-allow: a prompt to the agent, not UI
export const CONTINUE_PROMPT = "Continue";

/// Failed-turn recovery via the normal send path. A stopped Codex turn uses the composer's
/// resumeInterrupted instead (no new user message).
export const resumeThrough =
  (callNative: (method: string, params: Record<string, unknown>) => Promise<unknown>) => (): Promise<void> =>
    callNative("chat.send", { text: CONTINUE_PROMPT }).then(
      () => undefined,
      () => undefined,
    );

/// What an answer from a pane that moved to another chat since rejects with: the card says it was not
/// sent. An error code, never shown.
export const CHAT_CHANGED = "chat changed"; // l10n-allow: an error code for the card, never shown

/// A tagged ask's answer (NextStepCard.tsx) via the composer's `chat.send`, like Continue: queued
/// in order behind anything sent; settles when the send does. A failed send rejects so the card says
/// so and keeps its buttons (Leo, 2026-11-06: "I already replied to that"). An error `taken` (direct.ts
/// `send`: the started turn failed or the connection dropped after its echo) means acpmux took it and
/// it is in the transcript; resending would answer twice.
export const answerThrough =
  (callNative: (method: string, params: Record<string, unknown>) => Promise<unknown>) =>
  (text: string): Promise<void> =>
    callNative("chat.send", { text }).then(
      () => undefined,
      (error: unknown) => {
        if ((error as { taken?: unknown } | null)?.taken === true) return;
        // Its row sends it again by itself (direct.ts `resendItself`): on its way, not "Not sent".
        if ((error as { resending?: unknown } | null)?.resending === true) return;
        throw error;
      },
    );

/// The harness's own slash command Compact sends (Claude Code and Codex).
/// l10n-allow: a command to the agent, not UI
export const COMPACT_PROMPT = "/compact";

/// Whether the agent serves `/compact` (its `available_commands_update`).
export function offersCompact(commands: readonly SlashCommand[] | undefined): boolean {
  return commands?.some((command) => (command.source ?? "agent") === "agent" && command.name === "compact") ?? false;
}

/// A context-full failure's Compact: `COMPACT_PROMPT` via `chat.send`, like Continue. A failed send
/// says so on its own row. Settles when the send does.
export const compactThrough =
  (callNative: (method: string, params: Record<string, unknown>) => Promise<unknown>) => (): Promise<void> =>
    callNative("chat.send", { text: COMPACT_PROMPT }).then(
      () => undefined,
      () => undefined,
    );

/// The login command for Sign in again: the profile's `auth.login`, else acpmux's health-check one
/// (a CLI found on PATH has no profile, cx-gz0dz).
export function chatLoginCommand(
  catalog: AcpmuxSnapshot["catalog"],
  harness: string | undefined,
  health: HarnessHealth | undefined,
): string | undefined {
  const checked = health && health.id === harness ? health.login?.trim() : undefined;
  // Prefer the health command: it is the profile command after account-home qualification
  // (CODEX_HOME/CLAUDE_CONFIG_DIR); the catalog value is the unqualified fallback before health reports.
  const profile = catalog.find((entry) => entry.id === (harness ?? ""))?.auth?.login;
  return checked || profile || undefined;
}
