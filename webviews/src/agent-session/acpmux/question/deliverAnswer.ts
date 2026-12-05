import { callNative } from "../callNative";
import { declineReply, replyParams, type AgentQuestion, type QuestionReply } from "./model";

/// The page's action path (`callNative`), passed in so a test can stand in for the host.
export type AnswerCall = (method: string, params: Record<string, unknown>) => Promise<unknown>;

/// Sends a question's answer so it always reaches the agent (Leo, 2026-12-05: "ALSO THIS DOESNT
/// WORK"). His click came back "Couldn't send your answer" on a loaded Mac: the host refused the
/// answer for a click it saw too late (`transport.gesture_required`), and the agent was later told
/// "The user rejected this action". Now:
/// - a connection hiccup (the socket closed, a stalled read; never a refusal) is retried once;
/// - an answer the agent can no longer take as one (the click came too late for the host, the ask
///   is gone or was declined, its agent stopped waiting) goes in chat instead: the ask is declined
///   as answered in chat (`inChat`, acpmux tells the agent the answer follows, never that the
///   person rejected it), then "Answer to <question>: <choice>" is sent as the person's message.
/// Only an answer with `answers` (a Claude, Chief or Codex question) goes in chat; a decline, a
/// consent or a tool's Allow never does, and a refusal of one still rejects for the card to show.
export async function deliverAnswer(
  sent: QuestionReply,
  question: AgentQuestion | undefined,
  call: AnswerCall = callNative,
  /// The `chat.permission` params, when the caller shapes them (the shown chat's card names no chat).
  params: Record<string, unknown> = replyParams(sent),
): Promise<unknown> {
  let failure: unknown;
  try {
    return await call("chat.permission", params);
  } catch (error) {
    failure = error;
  }
  if (transient(failure)) {
    await new Promise((resolve) => setTimeout(resolve, RETRY_AFTER_MS));
    try {
      return await call("chat.permission", params);
    } catch (error) {
      failure = error;
    }
  }
  // The first try went through after all: its answer is the one acpmux kept.
  if (gone(failure) && answeredAlready(failure)) return undefined;
  const text = question ? answerText(question, sent) : undefined;
  if (!text || !sayInChat(failure)) throw failure;
  // Still waiting (a late click): decline it as answered in chat first, so the agent stops waiting
  // on the card and reads the answer next. A decline that fails (it is gone) changes nothing.
  const decline = question && !gone(failure) ? declineReply(question) : undefined;
  if (decline) {
    const { sessionId, ...rest } = replyParams(decline);
    const own = !("sessionId" in params);
    await call("chat.permission", { ...rest, ...(own ? {} : { sessionId }), inChat: true }).catch(() => undefined);
  }
  return call("chat.send", { text });
}

/// The answer as a chat message, one line per question: `Answer to "Which one?": B`. Undefined for
/// a reply that answers no question (a decline, a consent, an option pick).
export function answerText(question: AgentQuestion, sent: QuestionReply): string | undefined {
  if (!sent.answers || sent.optionId === question.source.rejectOption) return undefined;
  const lines = question.items.flatMap((item) => {
    const chosen = answerOf(sent.answers?.[item.prompt] ?? sent.answers?.[item.id]);
    return chosen ? [`Answer to "${item.prompt}": ${chosen}`] : [];
  });
  return lines.length > 0 ? lines.join("\n") : undefined;
}

/// One item's answer: Claude's string, or Codex's `{answers: [..]}`.
function answerOf(value: unknown): string | undefined {
  if (typeof value === "string") return value.trim() || undefined;
  const list = (value as { answers?: unknown } | null | undefined)?.answers;
  if (!Array.isArray(list)) return undefined;
  const joined = list.filter((entry): entry is string => typeof entry === "string").join(", ");
  return joined.trim() || undefined;
}

const fields = (error: unknown) =>
  typeof error === "object" && error !== null
    ? (error as { code?: unknown; reason?: unknown; message?: unknown; data?: unknown })
    : {};

/// The ask is no longer waiting: acpmux's `not_found` ("no pending permission", or `agent_gone`).
function gone(error: unknown): boolean {
  const { code, reason, message } = fields(error);
  return (
    reason === "agent_gone" ||
    code === -32002 ||
    (typeof message === "string" && (message.includes("no pending permission") || message.includes("agent_gone")))
  );
}

/// Already answered with an allow (`not_found` with `data.outcome`, `permission_settled.rs`): the
/// answer reached the agent, so nothing goes in chat.
function answeredAlready(error: unknown): boolean {
  const { data } = fields(error);
  const outcome = (data as { outcome?: { optionId?: unknown } } | undefined)?.outcome;
  const option = typeof outcome?.optionId === "string" ? outcome.optionId : "";
  return option.startsWith("allow");
}

/// The answer cannot go as the card's answer, but can as the person's message.
function sayInChat(error: unknown): boolean {
  const { code } = fields(error);
  if (code === "transport.gesture_required") return true;
  return gone(error) && !answeredAlready(error);
}

/// How long a retry waits for the connection to come back.
export const RETRY_AFTER_MS = 750;

/// A connection hiccup worth one more try, never a refusal: the pane's socket was not open
/// (`native.not_connected`), its read stalled (`read_stalled`), or acpmux was busy.
function transient(error: unknown): boolean {
  const { code, reason } = fields(error);
  return code === "native.not_connected" || reason === "read_stalled" || reason === "connection.busy";
}
