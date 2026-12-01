import { AgentFeedbackKind, AgentFeedbackTrace } from "@cmux-engine/contracts";
import { resolveEngineMcpToolId } from "@cmux-engine/shared/engineMcpToolPresentation";
import * as Effect from "effect/Effect";
import * as Schema from "effect/Schema";
import * as Struct from "effect/Struct";

// Code points, as the scrubber caps them, so a valid input stays a valid report after redaction.
const FeedbackText = Schema.String.check(Schema.isMaxCodePoints(300));

/** Turns the outline of a requested report covers at least. */
export const FEEDBACK_TRACE_TURNS = 5;

const reportFields = {
  kind: AgentFeedbackKind,
  subject: Schema.String.annotate({ description: "cmux tool name, `cmux-engine` command, or `general`." }),
  expected: FeedbackText,
  actual: FeedbackText,
  workaround: FeedbackText.annotate({ description: "What you did instead, or empty." }),
  // Annotate before the default: an annotation after it never reaches the JSON schema.
  userRequested: Schema.Boolean.annotate({ description: "The user asked for this report." }).pipe(
    Schema.withDecodingDefaultKey(Effect.succeed(false)),
  ),
};

export const FeedbackInput = Schema.Struct({
  ...reportFields,
  turns: Schema.Int.check(Schema.isGreaterThanOrEqualTo(1))
    .annotate({
      description: "How many recent turns, counting this one, the problem spans.",
    })
    .pipe(Schema.withDecodingDefaultKey(Effect.succeed(1))),
});

export const FeedbackTrace = AgentFeedbackTrace;
export type FeedbackTrace = AgentFeedbackTrace;

const storedFields = {
  id: Schema.String,
  threadId: Schema.NullOr(Schema.String),
  createdAt: Schema.String,
  source: Schema.Literals(["mcp", "cli"]),
  sent: Schema.Boolean,
};

export const FeedbackReport = Schema.Struct({
  ...reportFields,
  ...storedFields,
  trace: Schema.NullOr(FeedbackTrace),
});

/** What `engine_feedback` answers: the report, with only the size of what its trace attached. */
export const FeedbackSubmitResult = Schema.Struct({
  ...reportFields,
  ...storedFields,
  trace: Schema.NullOr(FeedbackTrace.mapFields(Struct.omit(["entries"]))),
});

export const FEEDBACK_AWAITING_APPROVAL_NOTE =
  "The user sees this report in a card and chooses there whether to send it and whether to include the conversation. Nothing is sent until they do, and you will not learn their choice. Do not wait for it or send it another way. Call again only if the user asks to change it; that shows a new card.";

/** What `engine_feedback` answers for a requested report: shown to the user, not yet sent. */
export const FeedbackAwaitingApproval = Schema.Struct({
  status: Schema.Literal("awaiting_approval"),
  note: Schema.String,
});
export type FeedbackAwaitingApproval = typeof FeedbackAwaitingApproval.Type;

export const FEEDBACK_OFF_MESSAGE =
  "Agent feedback is off. Turn it on in cmux under Settings > Labs, then try again.";

export class FeedbackOffError extends Schema.TaggedError<FeedbackOffError>()(
  "FeedbackOffError",
  {},
) {
  override get message() {
    return FEEDBACK_OFF_MESSAGE;
  }
}

export type FeedbackSource = "mcp" | "cli";

// Requested reports count when their card is shown, unprompted ones when stored.
export const MAX_REPORTS_PER_TURN = 3;
// Reports from no turn, such as `cmux-engine feedback`, have no turn to count in.
export const MAX_REPORTS_OUTSIDE_TURNS_PER_HOUR = 10;

// One machine sends a problem (a subject and the failed call it follows) once in this long, so a
// day's reports of a problem count machines. Repeats are kept here and not sent.
export const REPEAT_REPORT_WINDOW_HOURS = 24;

export class FeedbackLimitError extends Schema.TaggedError<FeedbackLimitError>()(
  "FeedbackLimitError",
  { scope: Schema.Literals(["turn", "hour", "cards"]) },
) {
  override get message() {
    switch (this.scope) {
      case "turn":
        return `This turn already sent ${MAX_REPORTS_PER_TURN} agent feedback reports; nothing was sent.`;
      case "cards":
        return `This turn already showed the user ${MAX_REPORTS_PER_TURN} agent feedback reports to approve; nothing was shown.`;
      case "hour":
        return `This machine already sent ${MAX_REPORTS_OUTSIDE_TURNS_PER_HOUR} agent feedback reports outside a turn in the last hour; nothing was sent.`;
    }
  }
}

export class FeedbackNotRequestedError extends Schema.TaggedError<FeedbackNotRequestedError>()(
  "FeedbackNotRequestedError",
  { source: Schema.Literals(["mcp", "cli"]) },
) {
  override get message() {
    return this.source === "cli"
      ? "Agent feedback is set to When I ask: ask your agent in a thread to send it, so you can approve what is sent."
      : "Agent feedback is set to When I ask: send a report only when the user asks for one.";
  }
}

export class FeedbackStorageError extends Schema.TaggedError<FeedbackStorageError>()(
  "FeedbackStorageError",
  { cause: Schema.Defect() },
) {
  override get message() {
    return "Could not save agent feedback.";
  }
}

/** The MCP client label `cmux-engine feedback` signs in with, so its reports count as `cli`. */
export const FEEDBACK_CLI_CLIENT_LABEL = "cmux-engine feedback cli";

/** Listed `cmux-engine` command paths a report may name. A CLI test keeps this in step with binCli. */
export const ENGINE_CLI_COMMANDS: ReadonlyArray<string> = [
  "cmux-engine",
  "cmux-engine help",
  "cmux-engine serve",
  "cmux-engine app",
  "cmux-engine pair",
  "cmux-engine auth",
  "cmux-engine auth connect-device",
  "cmux-engine auth connect-device approve",
  "cmux-engine auth connect-device list",
  "cmux-engine auth connect-device revoke",
  "cmux-engine auth pairing",
  "cmux-engine auth pairing create",
  "cmux-engine auth pairing list",
  "cmux-engine auth pairing revoke",
  "cmux-engine auth session",
  "cmux-engine auth session issue",
  "cmux-engine auth session list",
  "cmux-engine auth session revoke",
  "cmux-engine environment",
  "cmux-engine environment link",
  "cmux-engine environment list",
  "cmux-engine environment unlink",
  "cmux-engine browser",
  "cmux-engine browser setup",
  "cmux-engine project",
  "cmux-engine project add",
  "cmux-engine project remove",
  "cmux-engine project rename",
  "cmux-engine thread",
  "cmux-engine thread list",
  "cmux-engine thread start",
  "cmux-engine thread send",
  "cmux-engine thread show",
  "cmux-engine feedback",
  "cmux-engine feedback list",
  "cmux-engine workflow",
  "cmux-engine workflow start",
  "cmux-engine workflow list",
  "cmux-engine workflow show",
  "cmux-engine workflow resume",
  "cmux-engine workflow cancel",
  "cmux-engine workflow signal",
  "cmux-engine workflow withdraw",
  "cmux-engine workflow questions",
  "cmux-engine workflow hooks",
  "cmux-engine workflow store",
  "cmux-engine workflow store list",
  "cmux-engine workflow store set",
  "cmux-engine workflow store delete",
  "cmux-engine up",
  "cmux-engine status",
  "cmux-engine service",
  "cmux-engine service install",
  "cmux-engine service restart",
  "cmux-engine service uninstall",
  "cmux-engine service status",
  "cmux-engine service protect",
  "cmux-engine update",
  "cmux-engine install",
  "cmux-engine uninstall",
  "cmux-engine theme",
  "cmux-engine theme set",
  "cmux-engine theme clear",
  "cmux-engine theme show",
  "cmux-engine trace",
  "cmux-engine trace summary",
  "cmux-engine doctor",
  "cmux-engine policy",
  "cmux-engine policy show",
  "cmux-engine policy check",
  "cmux-engine policy templates",
  "cmux-engine policy settings",
  "cmux-engine triage",
  "cmux-engine connect",
  "cmux-engine connect link",
  "cmux-engine connect login",
  "cmux-engine connect logout",
  "cmux-engine connect publish",
  "cmux-engine connect status",
  "cmux-engine connect unlink",
];

export type FeedbackInput = typeof FeedbackInput.Type;
export type FeedbackReport = typeof FeedbackReport.Type;

export const FEEDBACK_SUBJECT_MESSAGE =
  "Set subject to the exact cmux tool name, the cmux-engine command, or `general`.";

// The shared resolver knows the presented tools; the prefix covers the rest, such as these.
// Codex also registers `cmux-engine-direct` for cmux tools it keeps out of Code Mode.
const ENGINE_PREFIX = /^(?:mcp__cmux[-_]?engine(?:[-_]direct)?__|cmux[-_]?engine(?:[-_]direct)?[.:/])/iu;

/** The bare name of a registered cmux tool however a provider prefixed it, else undefined. */
export const resolveEngineToolName = (name: string, toolNames: ReadonlyArray<string>) => {
  const tool = resolveEngineMcpToolId(name) ?? name.replace(ENGINE_PREFIX, "");
  if (toolNames.includes(tool)) return tool;
  // OpenCode 2 prefixes tools with `cmux-engine-<thread>_`, underscores and all: the longest name wins.
  if (!/^cmux-engine-/iu.test(name)) return undefined;
  return toolNames
    .filter((candidate) => name.endsWith(`_${candidate}`))
    .toSorted((a, b) => b.length - a.length)[0];
};

/** The stored subject, or undefined when the value names no cmux tool, `cmux-engine` command, or `general`. */
export const resolveFeedbackSubject = (value: string, toolNames: ReadonlyArray<string>) => {
  const subject = value.trim();
  if (subject === "general" || ENGINE_CLI_COMMANDS.includes(subject)) return subject;
  return resolveEngineToolName(subject, toolNames);
};
