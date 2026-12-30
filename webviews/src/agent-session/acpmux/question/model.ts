// A question an agent asks a person, independent of the harness that asked. This is a 1:1 port
// of the Swift package Packages/Shared/CmuxAgentQuestion (AgentQuestion.swift,
// AgentQuestion+Permission.swift, AgentQuestionAnswer.swift); both ports read the same JSON
// fixtures in its Fixtures/ directory, and the JSON shape of every type here is the Swift
// Codable shape (absent optional fields are omitted, never null).

/// The asking harness. It decides the answer's wire shape: `claude` answers are keyed by
/// question text, `codex` by question id, `acp` by the chosen permission option, and the
/// `chief` (asking in a Home conversation) answers like Claude.
export type Harness = "claude" | "codex" | "acp" | "chief";
const HARNESSES: readonly Harness[] = ["claude", "codex", "acp", "chief"];

/// Who asked, and where the answer goes.
export type Source = {
  harness: Harness;
  /// acpmux session id (the agent tab or the Chief's session).
  session: string;
  /// acpmux permission id; the answer goes to `_acpmux/permission_respond`.
  permission?: string;
  /// The harness's tool call id, when it has one.
  toolCall?: string;
  /// The display name of the asking agent ("Claude Code", "Chief").
  agentName?: string;
  /// The permission option that submits answers (`allow_once`).
  answerOption?: string;
  /// The permission option that declines the ask (`reject_once`).
  rejectOption?: string;
  /// The agent goes on working while the ask waits (Codex's `request_user_input_async`, acpmux
  /// hub/questions.rs `delivery: "async"`): it ends unanswered when a new message moves on.
  async?: boolean;
};

/// Content shown beside the options while one is highlighted (a code sample, a layout sketch).
/// `html` is a fragment with inline styles (Claude Code launched with
/// `CLAUDE_CODE_QUESTION_PREVIEW_FORMAT=html`, acpmux hub/questions.rs): the card draws it in a
/// frame that runs no script and loads nothing, never into the pane's own document.
export type Preview = { text: string; format: PreviewFormat };
export type PreviewFormat = "markdown" | "monospace" | "html";
const PREVIEW_FORMATS: readonly PreviewFormat[] = ["markdown", "monospace", "html"];

export type Option = {
  /// Stable within its item: the harness's option id, else the label.
  id: string;
  label: string;
  detail?: string;
  preview?: Preview;
};

/// One question of an ask.
export type Item = {
  /// Stable within the ask: the harness's id, else `q<index>`.
  id: string;
  /// A short label shown as a chip above the prompt ("Auth method").
  header?: string;
  prompt: string;
  options: Option[];
  multiSelect: boolean;
  /// Whether the person may type an answer that is not an option.
  allowsOther: boolean;
};

/// What was chosen for one item.
export type Selection = {
  /// Option ids in the order the item lists them.
  optionIDs: string[];
  /// Free text typed into "Other", trimmed; absent when empty.
  other?: string;
};

/// Who answered. The owner stamps it from the connection, never from the client's claim.
export type Respondent = {
  /// Conversation participant (`user_local`, `user_<id>`).
  participant?: string;
  displayName?: string;
  /// The answering device's name ("Lawrence's iPhone").
  device?: string;
  /// True when the answer came through the remote relay from a paired device.
  isRemote: boolean;
  /// True when an agent session above this one answered (acpmux `subsession_answer.rs`): its
  /// `displayName` is that session's name, which its agent may choose, so it never reads as a person.
  isSession?: boolean;
};

/// A person's answer, harness-neutral: one selection per item id.
export type Answer = {
  selections: Record<string, Selection>;
  respondent?: Respondent;
  /// Milliseconds since 1970, stamped by the owner.
  answeredAtMs?: number;
};

/// Why an ask ended unanswered, when its record says: `skipped`, the person declined it (Skip sent
/// the ask's reject option); `stopped`, acpmux cancelled it without an answer (the turn was stopped,
/// or the chat closed or restarted) on an ask whose Skip would have sent the reject option instead.
/// Absent when the record can't tell the two apart. `answeredInChat`: the person replied in their own
/// words instead of picking (a typed prompt while it waited, or right after it was declined for one;
/// direct.ts `answeredInChat`), so it was answered, only not on the card. `expired`: an async ask
/// (`Source.async`) that ended with no answer and no Skip: a new message of the person's moved on
/// (the agent withdrew it), the turn stopped, or the chat closed.
export type CancelReason = "skipped" | "stopped" | "answeredInChat" | "expired";

/// Where the ask stands. Only the owner moves it out of `pending`; clients render it.
export type State =
  | { kind: "pending" }
  | { kind: "answered"; answer: Answer }
  | { kind: "cancelled"; reason?: CancelReason };

/// One ask: one to four items, the source that decides the answer's shape, and its state.
export type AgentQuestion = {
  /// The acpmux permission id, or the conversation part id for a question posted in Home.
  id: string;
  source: Source;
  items: Item[];
  state: State;
};

/// Why an answer cannot be sent.
export type Problem =
  | { kind: "unanswered"; item: string }
  | { kind: "tooManyChoices"; item: string }
  | { kind: "unknownOption"; item: string; option: string }
  | { kind: "otherNotAllowed"; item: string }
  | { kind: "unknownItem"; item: string }
  | { kind: "notPending" };

/// Thrown by `reply` with the first problem of an incomplete or invalid answer.
export class QuestionProblemError extends Error {
  constructor(readonly problem: Problem) {
    super(`agent question answer refused: ${problem.kind}`);
    this.name = "QuestionProblemError";
  }
}

/// What a client sends to `_acpmux/permission_respond` to answer a question.
export type QuestionReply = {
  session: string;
  permissionId: string;
  /// Absent cancels the request.
  optionId?: string;
  /// The harness-shaped answers acpmux puts into the tool's input.
  answers?: Record<string, unknown>;
  /// Claude Code's AskUserQuestion `annotations`, keyed by question text: the chosen option's
  /// preview, so the agent reads which mockup the person picked. acpmux checks the preview
  /// against the question's options and hands the agent its own text.
  annotations?: Record<string, { preview?: string; notes?: string }>;
};

// MARK: JSON reading (AgentQuestionJSON)

type Json = unknown;
type JsonObject = Record<string, Json>;

const isObject = (value: Json): value is JsonObject =>
  typeof value === "object" && value !== null && !Array.isArray(value);
const field = (value: Json, key: string): Json => (isObject(value) ? value[key] : undefined);
/// Follows a `/`-separated path of object keys; undefined when a key is missing.
function at(value: Json, path: string): Json {
  let current = value;
  let start = 0;
  while (current !== undefined) {
    const slash = path.indexOf("/", start);
    if (slash < 0) return field(current, start === 0 ? path : path.slice(start));
    current = field(current, path.slice(start, slash));
    start = slash + 1;
  }
  return undefined;
}
const string = (value: Json): string | undefined => (typeof value === "string" ? value : undefined);
/// A non-empty string after trimming whitespace.
const text = (value: Json): string | undefined => {
  const trimmed = string(value)?.trim();
  return trimmed ? trimmed : undefined;
};
const bool = (value: Json): boolean | undefined => (typeof value === "boolean" ? value : undefined);
const array = (value: Json): Json[] | undefined => (Array.isArray(value) ? value : undefined);

/// Copies `fields` without its undefined entries, so an absent optional is absent (Codable shape).
function compact<T extends object>(fields: T): T {
  const out: Record<string, unknown> = {};
  const record = fields as Record<string, unknown>;
  for (const key in record) {
    const value = record[key];
    if (value !== undefined) out[key] = value;
  }
  return out as T;
}

// MARK: Construction helpers

/// A selection with its Other text trimmed and dropped when empty (Swift `Selection.init`).
export function selection(optionIDs: string[] = [], other?: string): Selection {
  const trimmed = other?.trim();
  return compact({ optionIDs, other: trimmed ? trimmed : undefined });
}

const selectionIsEmpty = (value: Selection | undefined) => !value || (value.optionIDs.length === 0 && !value.other);

/// The agent's own pick among its choices: Claude Code writes it into the label ("Remove both
/// (Recommended)"). A place that answers outside the chat (the composer hat, Home's Needs you) draws
/// the label without it and marks the button instead; the answer still sends the option as asked.
const RECOMMENDED = /\s*\(recommended\)\s*$/i;
export function recommendedLabel(label: string): { label: string; recommended: boolean } {
  const bare = label.replace(RECOMMENDED, "").trim();
  return bare && bare !== label.trim() ? { label: bare, recommended: true } : { label, recommended: false };
}

/// True when at least one option carries a preview: the card then shows the highlighted
/// option's preview beside the list.
export const hasPreviews = (item: Item): boolean => item.options.some((option) => option.preview !== undefined);

/// The two buttons a yes-or-no ask draws as (QuestionCard), as indexes into its one item's options:
/// one single-choice question offering exactly the permission's own Allow and Deny (`answerOption`,
/// `rejectOption`), with no Other and no previews, like the daemon's folder trust card. Undefined
/// for any other ask, which keeps its option list, Skip and Submit.
export function consentChoice(question: AgentQuestion): { accept: number; reject: number } | undefined {
  const [item, ...more] = question.items;
  if (!item || more.length > 0 || item.multiSelect || item.allowsOther || item.options.length !== 2) return undefined;
  if (hasPreviews(item)) return undefined;
  const { answerOption, rejectOption } = question.source;
  const accept = item.options.findIndex((option) => option.id === answerOption);
  const reject = item.options.findIndex((option) => option.id === rejectOption);
  return accept < 0 || reject < 0 || accept === reject ? undefined : { accept, reject };
}

export const isPending = (question: AgentQuestion): boolean => question.state.kind === "pending";

/// The first item's prompt, for notifications, previews and search.
export const questionSummary = (question: AgentQuestion): string => question.items[0]?.prompt ?? "";

/// The catalog key of the line Copy gives an unanswered ask (its `{prompt}` is `questionSummary`): how
/// it ended when the record says (`CancelReason`), else "Not answered". The card says the same
/// outcome (`question.outcome.*`) under the question.
export const cancelledKey = (
  question: AgentQuestion,
): "question.skipped" | "question.stopped" | "question.answeredInChat" | "question.expired" | "question.cancelled" => {
  const reason = question.state.kind === "cancelled" ? question.state.reason : undefined;
  return reason === "skipped"
    ? "question.skipped"
    : reason === "stopped"
      ? "question.stopped"
      : reason === "answeredInChat"
        ? "question.answeredInChat"
        : reason === "expired"
          ? "question.expired"
          : "question.cancelled";
};

// MARK: Mapping a permission request (AgentQuestion+Permission.swift)

/// An acpmux `permission_request` record: the ACP `session/request_permission` params plus
/// acpmux's permission id and the session it belongs to.
export type PermissionRecord = { permissionId: string; session: string; request: Json };

type PermissionOption = { id: string; name: string; kind?: string };

function permissionOptions(request: Json): PermissionOption[] {
  const raw = array(field(request, "options"));
  if (!raw || raw.length === 0) return [];
  const out: PermissionOption[] = [];
  for (let i = 0; i < raw.length; i += 1) {
    const option = raw[i];
    const id = text(field(option, "optionId"));
    if (!id) continue;
    out.push({ id, name: text(field(option, "name")) ?? id, kind: string(field(option, "kind")) });
  }
  return out;
}

/// Option ids must be unique within an item: a repeated label gets `#2`, `#3`.
function uniqueOptions(options: Option[]): Option[] {
  const seen = new Map<string, number>();
  return options.map((option) => {
    const count = (seen.get(option.id) ?? 0) + 1;
    seen.set(option.id, count);
    return count > 1 ? { ...option, id: `${option.id}#${count}` } : option;
  });
}

/// Claude Code: `{question, header, options: [{label, description, preview}], multiSelect}`.
/// Answers are keyed by question text, so items keep positional ids.
function claudeItem(value: Json, index: number): Item | undefined {
  const prompt = text(field(value, "question"));
  if (prompt === undefined) return undefined;
  const rawOptions = array(field(value, "options"));
  const parsedOptions: Option[] = [];
  if (rawOptions) {
    for (let i = 0; i < rawOptions.length; i += 1) {
      const option = rawOptions[i];
      const label = text(field(option, "label"));
      if (label === undefined) continue;
      const preview = text(field(option, "preview"));
      parsedOptions.push(
        compact({
          id: label,
          label,
          detail: text(field(option, "description")),
          preview: preview === undefined ? undefined : { text: preview, format: "monospace" as const },
        }),
      );
    }
  }
  const options = uniqueOptions(parsedOptions);
  return compact({
    id: `q${index}`,
    header: text(field(value, "header")),
    prompt,
    options,
    multiSelect: bool(field(value, "multiSelect")) ?? false,
    allowsOther: true,
  });
}

/// Codex: `{id, header, question, isOther, options: [{label, description}] | null}`.
/// Answers are keyed by `id`; a question with no options takes free text.
function codexItem(value: Json, index: number): Item | undefined {
  const prompt = text(field(value, "question"));
  if (prompt === undefined) return undefined;
  const rawOptions = array(field(value, "options"));
  const parsedOptions: Option[] = [];
  if (rawOptions) {
    for (let i = 0; i < rawOptions.length; i += 1) {
      const option = rawOptions[i];
      const label = text(field(option, "label"));
      if (label === undefined) continue;
      parsedOptions.push(compact({ id: label, label, detail: text(field(option, "description")) }));
    }
  }
  const options = uniqueOptions(parsedOptions);
  const allowsOther = bool(field(value, "isOther")) ?? options.length === 0;
  return compact({
    id: text(field(value, "id")) ?? `q${index}`,
    header: text(field(value, "header")),
    prompt,
    options,
    multiSelect: bool(field(value, "multiSelect")) ?? false,
    allowsOther: allowsOther || options.length === 0,
  });
}

/// Decodes one `Option` in its Codable form; undefined when a required field is missing.
function decodeOption(value: Json): Option | undefined {
  const id = string(field(value, "id"));
  const label = string(field(value, "label"));
  const detail = field(value, "detail");
  const preview = field(value, "preview");
  if (id === undefined || label === undefined) return undefined;
  if (detail !== undefined && detail !== null && typeof detail !== "string") return undefined;
  let decodedPreview: Preview | undefined;
  if (preview !== undefined && preview !== null) {
    const previewText = string(field(preview, "text"));
    const format = field(preview, "format");
    const known = PREVIEW_FORMATS.find((candidate) => candidate === format);
    if (previewText === undefined || !known) return undefined;
    decodedPreview = { text: previewText, format: known };
  }
  return compact({ id, label, detail: string(detail), preview: decodedPreview });
}

/// Decodes one `Item` in its Codable form: `multiSelect` defaults to false and `allowsOther` to
/// true when absent, so other writers (the daemon, the web gallery) may omit them.
function decodeItem(value: Json): Item | undefined {
  const id = string(field(value, "id"));
  const prompt = string(field(value, "prompt"));
  const header = field(value, "header");
  const rawOptions = field(value, "options");
  const multiSelect = field(value, "multiSelect");
  const allowsOther = field(value, "allowsOther");
  if (id === undefined || prompt === undefined) return undefined;
  if (header !== undefined && header !== null && typeof header !== "string") return undefined;
  if (rawOptions !== undefined && rawOptions !== null && !Array.isArray(rawOptions)) return undefined;
  if (multiSelect !== undefined && multiSelect !== null && typeof multiSelect !== "boolean") return undefined;
  if (allowsOther !== undefined && allowsOther !== null && typeof allowsOther !== "boolean") return undefined;
  const options: Option[] = [];
  for (const option of array(rawOptions) ?? []) {
    const decoded = decodeOption(option);
    if (!decoded) return undefined;
    options.push(decoded);
  }
  return compact({
    id,
    header: string(header),
    prompt,
    options,
    multiSelect: bool(multiSelect) ?? false,
    allowsOther: bool(allowsOther) ?? true,
  });
}

/// The daemon's normalized shape: `{harness, agent, items: [Item]}`. All items decode or none.
function normalizedItems(value: Json): Item[] | undefined {
  const items = array(field(value, "items"));
  if (!items) return undefined;
  const decoded: Item[] = [];
  for (const item of items) {
    const next = decodeItem(item);
    if (!next) return undefined;
    decoded.push(next);
  }
  return decoded;
}

/// Maps an acpmux `permission_request` record to a question, or undefined when the request is
/// an ordinary tool permission.
///
/// Precedence: the daemon's normalized `toolCall._meta.acpmux.question` when present, then
/// Claude Code's AskUserQuestion input, then a Codex user-input request, then any request
/// marked interactive (its permission options become the choices).
export function questionFromPermission(record: PermissionRecord): AgentQuestion | undefined {
  const { permissionId, session, request } = record;
  const toolCall = field(request, "toolCall");
  const input = field(toolCall, "rawInput");
  const options = permissionOptions(request);
  let answerOption: string | undefined;
  let rejectOption: string | undefined;
  for (let i = 0; i < options.length; i += 1) {
    const option = options[i]!;
    if (answerOption === undefined && option.kind === "allow_once") answerOption = option.id;
    else if (rejectOption === undefined && option.kind === "reject_once") rejectOption = option.id;
  }
  const base = {
    session,
    permission: permissionId,
    toolCall: string(field(toolCall, "toolCallId")),
    answerOption,
    rejectOption,
  };
  const normalized = at(toolCall, "_meta/acpmux/question");
  const isAsync =
    string(field(normalized, "delivery")) === "async" ||
    string(at(toolCall, "_meta/codexAppServer/delivery")) === "async";
  const question = (harness: Harness, agentName: string | undefined, items: Item[]): AgentQuestion => ({
    id: permissionId,
    source: compact({ harness, ...base, agentName, async: (harness === "codex" && isAsync) || undefined }),
    items,
    state: { kind: "pending" },
  });

  if (normalized !== undefined) {
    const items = normalizedItems(normalized);
    if (items && items.length > 0) {
      const named = string(field(normalized, "harness"));
      const harness = HARNESSES.find((candidate) => candidate === named) ?? "acp";
      return question(harness, text(field(normalized, "agent")), items);
    }
  }
  const claudeTool = string(at(toolCall, "_meta/claude/tool"));
  const questions = array(field(input, "questions")) ?? [];
  const isCodex =
    at(toolCall, "_meta/codex") !== undefined || questions.some((value) => text(field(value, "id")) !== undefined);
  if (claudeTool === "AskUserQuestion" || (questions.length > 0 && !isCodex)) {
    const items: Item[] = [];
    for (let index = 0; index < questions.length; index += 1) {
      const item = claudeItem(questions[index], index);
      if (item) items.push(item);
    }
    return items.length > 0 ? question("claude", "Claude Code", items) : undefined;
  }
  if (isCodex) {
    const items: Item[] = [];
    for (let index = 0; index < questions.length; index += 1) {
      const item = codexItem(questions[index], index);
      if (item) items.push(item);
    }
    return items.length > 0 ? question("codex", "Codex", items) : undefined;
  }
  const interactive =
    bool(at(toolCall, "_meta/acpmux/interactive")) === true || bool(at(toolCall, "_meta/claude/interactive")) === true;
  if (!interactive || options.length === 0) return undefined;
  const prompt = text(field(toolCall, "title")) ?? "";
  const choices = options.map((option) => ({ id: option.id, label: option.name }));
  return question("acp", undefined, [{ id: "q0", prompt, options: choices, multiSelect: false, allowsOther: false }]);
}

// MARK: Answers (AgentQuestionAnswer.swift)

/// Checks `answer` against its question. An item is answered by exactly one option or Other
/// text (single select), or by one or more options plus optional Other text (multi-select).
export function answerProblems(question: AgentQuestion, answer: Answer): Problem[] {
  if (!isPending(question)) return [{ kind: "notPending" }];
  const itemIds = new Set<string>();
  for (let i = 0; i < question.items.length; i += 1) itemIds.add(question.items[i]!.id);
  const unknownItems: string[] = [];
  for (const key in answer.selections) {
    if (Object.hasOwn(answer.selections, key) && !itemIds.has(key)) unknownItems.push(key);
  }
  if (unknownItems.length > 1) unknownItems.sort();
  const problems: Problem[] = [];
  for (let i = 0; i < unknownItems.length; i += 1) {
    problems.push({ kind: "unknownItem", item: unknownItems[i]! });
  }
  for (let i = 0; i < question.items.length; i += 1) {
    const item = question.items[i]!;
    const chosen = answer.selections[item.id] ?? selection();
    if (selectionIsEmpty(chosen)) {
      problems.push({ kind: "unanswered", item: item.id });
      continue;
    }
    if (chosen.optionIDs.length > 0) {
      if (chosen.optionIDs.length > 2 && item.options.length > 4) {
        const optionIds = new Set<string>();
        for (let j = 0; j < item.options.length; j += 1) optionIds.add(item.options[j]!.id);
        for (let j = 0; j < chosen.optionIDs.length; j += 1) {
          const option = chosen.optionIDs[j]!;
          if (!optionIds.has(option)) problems.push({ kind: "unknownOption", item: item.id, option });
        }
      } else {
        for (let j = 0; j < chosen.optionIDs.length; j += 1) {
          const option = chosen.optionIDs[j]!;
          let found = false;
          for (let k = 0; k < item.options.length; k += 1) {
            if (item.options[k]!.id === option) {
              found = true;
              break;
            }
          }
          if (!found) problems.push({ kind: "unknownOption", item: item.id, option });
        }
      }
    }
    if (chosen.other && !item.allowsOther) problems.push({ kind: "otherNotAllowed", item: item.id });
    if (!item.multiSelect && chosen.optionIDs.length + (chosen.other ? 1 : 0) > 1)
      problems.push({ kind: "tooManyChoices", item: item.id });
  }
  return problems;
}

/// The chosen option labels in the item's order, then the Other text.
function labels(item: Item, chosen: Selection | undefined): string[] {
  if (!chosen) return [];
  const picked: string[] = [];
  const ids = chosen.optionIDs;
  if (ids.length === 1) {
    const target = ids[0]!;
    for (let i = 0; i < item.options.length; i += 1) {
      const option = item.options[i]!;
      if (option.id === target) picked.push(option.label);
    }
  } else if (ids.length > 1) {
    const idSet = new Set(ids);
    for (let i = 0; i < item.options.length; i += 1) {
      const option = item.options[i]!;
      if (idSet.has(option.id)) picked.push(option.label);
    }
  }
  if (chosen.other) picked.push(chosen.other);
  return picked;
}

/// The reply that submits `answer`, in the asking harness's shape. Throws a
/// `QuestionProblemError` with the first problem when the answer is incomplete or invalid.
export function reply(question: AgentQuestion, answer: Answer): QuestionReply {
  const problem = answerProblems(question, answer)[0];
  if (problem) throw new QuestionProblemError(problem);
  const { session, permission, harness, answerOption } = question.source;
  if (permission === undefined) throw new QuestionProblemError({ kind: "notPending" });
  switch (harness) {
    case "acp": {
      // One item; its option ids are the permission options.
      const optionId = answer.selections[question.items[0]!.id]?.optionIDs[0];
      return compact({ session, permissionId: permission, optionId });
    }
    case "claude":
    case "chief": {
      // Claude Code reads `answers` keyed by question text; several choices are one
      // comma-separated string.
      const answers: Record<string, string> = {};
      for (const item of question.items) answers[item.prompt] = labels(item, answer.selections[item.id]).join(", ");
      const sent: QuestionReply = {
        session,
        permissionId: permission,
        optionId: answerOption ?? "allow_once",
        answers,
      };
      // Only Claude Code reads annotations; the Chief's answers stay as they were.
      const annotations = harness === "claude" ? chosenPreviews(question, answer) : undefined;
      return annotations ? { ...sent, annotations } : sent;
    }
    case "codex": {
      // Codex reads `{id: {answers: [String]}}`.
      const answers: Record<string, { answers: string[] }> = {};
      for (const item of question.items) answers[item.id] = { answers: labels(item, answer.selections[item.id]) };
      return { session, permissionId: permission, optionId: answerOption ?? "allow_once", answers };
    }
  }
}

/// The most UTF-8 bytes of one annotation string the pane relay passes (`policy.json`
/// `question_answers.maximum_annotation_bytes`, Swift `maximumAnnotationBytes`).
const MAX_ANNOTATION_BYTES = 65536;

function utf8Fits(text: string, limit: number): boolean {
  if (text.length > limit) return false;
  if (text.length * 3 <= limit) return true;
  let bytes = 0;
  for (let i = 0; i < text.length; i += 1) {
    const code = text.charCodeAt(i);
    if (code <= 0x7f) bytes += 1;
    else if (code <= 0x7ff) bytes += 2;
    else if (code >= 0xd800 && code <= 0xdbff && i + 1 < text.length) {
      const next = text.charCodeAt(i + 1);
      if (next >= 0xdc00 && next <= 0xdfff) {
        bytes += 4;
        i += 1;
      } else bytes += 3;
    } else bytes += 3;
    if (bytes > limit) return false;
  }
  return true;
}

/// The preview of each single-select item's chosen option, keyed by question text, or undefined
/// when no chosen option has one (or each is over the relay's bound). Claude Code shows previews
/// only for single-select questions.
function chosenPreviews(question: AgentQuestion, answer: Answer): QuestionReply["annotations"] {
  let previews: NonNullable<QuestionReply["annotations"]> | undefined;
  for (let i = 0; i < question.items.length; i += 1) {
    const item = question.items[i]!;
    const chosen = answer.selections[item.id];
    if (item.multiSelect || !chosen || chosen.other) continue;
    const target = chosen.optionIDs[0];
    if (target === undefined) continue;
    let preview: string | undefined;
    for (let j = 0; j < item.options.length; j += 1) {
      const option = item.options[j]!;
      if (option.id === target) {
        preview = option.preview?.text;
        break;
      }
    }
    // Left out past the relay's bound, which would refuse the whole answer for it.
    if (preview !== undefined && utf8Fits(preview, MAX_ANNOTATION_BYTES)) {
      previews ??= {};
      previews[item.prompt] = { preview };
    }
  }
  return previews;
}

/// The reply that declines the question: the harness's reject option, else a cancel. Never an allow.
export function declineReply(question: AgentQuestion): QuestionReply | undefined {
  const { session, permission, rejectOption } = question.source;
  if (permission === undefined) return undefined;
  return compact({ session, permissionId: permission, optionId: rejectOption });
}

/// The `_acpmux/permission_respond` params of a reply.
export function replyParams(sent: QuestionReply): Record<string, unknown> {
  return compact({
    sessionId: sent.session,
    permissionId: sent.permissionId,
    optionId: sent.optionId,
    answers: sent.answers,
    annotations: sent.annotations,
  });
}

/// The chosen labels of one item, joined: "OAuth, Passkeys".
export const itemAnswerText = (item: Item, answer: Answer): string =>
  labels(item, answer.selections[item.id]).join(", ");

/// One line per item for the answered card and notifications: "Auth method: OAuth, Passkeys".
export function summaryLines(question: AgentQuestion, answer: Answer): string[] {
  return question.items.map((item) => `${item.header ?? item.prompt}: ${itemAnswerText(item, answer)}`);
}
