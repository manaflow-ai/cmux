// A question an agent asks a person, independent of the harness that asked. This is a 1:1 port
// of the Swift package Packages/Shared/CmuxAgentQuestion (AgentQuestion.swift,
// AgentQuestion+Permission.swift, AgentQuestionAnswer.swift); both ports read the same JSON
// fixtures in its Fixtures/ directory, and the JSON shape of every type here is the Swift
// Codable shape (absent optional fields are omitted, never null).

/// The asking harness. It decides the answer's wire shape: `claude` answers are keyed by
/// question text, `codex` by question id, `acp` by the chosen permission option, and the
/// `chief` (asking in a Home conversation) answers like Claude.
export type Harness = "claude" | "codex" | "acp" | "chief";
const HARNESS_SET = new Set<string>(["claude", "codex", "acp", "chief"]);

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
};

/// Content shown beside the options while one is highlighted (a code sample, a layout sketch).
/// `html` is a fragment with inline styles (Claude Code launched with
/// `CLAUDE_CODE_QUESTION_PREVIEW_FORMAT=html`, acpmux hub/questions.rs): the card draws it in a
/// frame that runs no script and loads nothing, never into the pane's own document.
export type Preview = { text: string; format: PreviewFormat };
export type PreviewFormat = "markdown" | "monospace" | "html";
const PREVIEW_FORMAT_SET = new Set<string>(["markdown", "monospace", "html"]);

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
/// direct.ts `answeredInChat`), so it was answered, only not on the card.
export type CancelReason = "skipped" | "stopped" | "answeredInChat";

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
const at2 = (value: Json, k1: string, k2: string): Json => field(field(value, k1), k2);
const at3 = (value: Json, k1: string, k2: string, k3: string): Json => field(field(field(value, k1), k2), k3);
const string = (value: Json): string | undefined => (typeof value === "string" ? value : undefined);
/// A non-empty string after trimming whitespace.
function text(value: Json): string | undefined {
  if (typeof value !== "string") return undefined;
  const len = value.length;
  if (len === 0) return undefined;
  const first = value.charCodeAt(0);
  const last = value.charCodeAt(len - 1);
  if (first > 32 && first < 127 && last > 32 && last < 127) return value;
  const trimmed = value.trim();
  return trimmed.length > 0 ? trimmed : undefined;
}
const bool = (value: Json): boolean | undefined => (typeof value === "boolean" ? value : undefined);
const array = (value: Json): Json[] | undefined => (Array.isArray(value) ? value : undefined);

/// Copies `fields` without its undefined entries, so an absent optional is absent (Codable shape).
// MARK: Construction helpers

/// A selection with its Other text trimmed and dropped when empty (Swift `Selection.init`).
export function selection(optionIDs: string[] = [], other?: string): Selection {
  const trimmed = other !== undefined ? other.trim() : undefined;
  return trimmed ? { optionIDs, other: trimmed } : { optionIDs };
}

const selectionIsEmpty = (value: Selection | undefined) => !value || (value.optionIDs.length === 0 && !value.other);

/// The agent's own pick among its choices: Claude Code writes it into the label ("Remove both
/// (Recommended)"). A place that answers outside the chat (the composer hat, Home's Needs you) draws
/// the label without it and marks the button instead; the answer still sends the option as asked.
const RECOMMENDED = /\s*\(recommended\)\s*$/i;
export function recommendedLabel(label: string): { label: string; recommended: boolean } {
  let end = label.length;
  while (end > 0) {
    const c = label.charCodeAt(end - 1);
    if (c <= 32) end -= 1;
    else if (c >= 128) break;
    else {
      if (c !== 41) return { label, recommended: false };
      break;
    }
  }
  if (end === 0) return { label, recommended: false };
  const bare = label.replace(RECOMMENDED, "").trim();
  return bare && bare !== label.trim() ? { label: bare, recommended: true } : { label, recommended: false };
}

/// True when at least one option carries a preview: the card then shows the highlighted
/// option's preview beside the list.
export function hasPreviews(item: Item): boolean {
  const options = item.options;
  for (let i = 0; i < options.length; i += 1) {
    if (options[i]!.preview !== undefined) return true;
  }
  return false;
}

/// The two buttons a yes-or-no ask draws as (QuestionCard), as indexes into its one item's options:
/// one single-choice question offering exactly the permission's own Allow and Deny (`answerOption`,
/// `rejectOption`), with no Other and no previews, like the daemon's folder trust card. Undefined
/// for any other ask, which keeps its option list, Skip and Submit.
export function consentChoice(question: AgentQuestion): { accept: number; reject: number } | undefined {
  if (question.items.length !== 1) return undefined;
  const item = question.items[0]!;
  if (item.multiSelect || item.allowsOther || item.options.length !== 2) return undefined;
  const opt0 = item.options[0]!;
  const opt1 = item.options[1]!;
  if (opt0.preview !== undefined || opt1.preview !== undefined) return undefined;
  const { answerOption, rejectOption } = question.source;
  const accept = opt0.id === answerOption ? 0 : opt1.id === answerOption ? 1 : -1;
  const reject = opt0.id === rejectOption ? 0 : opt1.id === rejectOption ? 1 : -1;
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
): "question.skipped" | "question.stopped" | "question.answeredInChat" | "question.cancelled" => {
  const reason = question.state.kind === "cancelled" ? question.state.reason : undefined;
  return reason === "skipped"
    ? "question.skipped"
    : reason === "stopped"
      ? "question.stopped"
      : reason === "answeredInChat"
        ? "question.answeredInChat"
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
  const len = options.length;
  if (len <= 1) return options;
  if (len === 2) {
    if (options[0]!.id === options[1]!.id) {
      options[1] = { ...options[1]!, id: `${options[1]!.id}#2` };
    }
    return options;
  }
  const seen = new Map<string, number>();
  for (let i = 0; i < len; i += 1) {
    const option = options[i]!;
    const count = (seen.get(option.id) ?? 0) + 1;
    seen.set(option.id, count);
    if (count > 1) options[i] = { ...option, id: `${option.id}#${count}` };
  }
  return options;
}

/// Claude Code: `{question, header, options: [{label, description, preview}], multiSelect}`.
/// Answers are keyed by question text, so items keep positional ids.
function claudeItem(value: Json, index: number): Item | undefined {
  const prompt = text(field(value, "question"));
  if (prompt === undefined) return undefined;
  const rawOptions = array(field(value, "options"));
  const options: Option[] = [];
  if (rawOptions) {
    for (let i = 0; i < rawOptions.length; i += 1) {
      const option = rawOptions[i];
      const label = text(field(option, "label"));
      if (label === undefined) continue;
      const opt: Option = { id: label, label };
      const detail = text(field(option, "description"));
      if (detail !== undefined) opt.detail = detail;
      const preview = text(field(option, "preview"));
      if (preview !== undefined) opt.preview = { text: preview, format: "monospace" };
      options.push(opt);
    }
  }
  const item: Item = {
    id: `q${index}`,
    prompt,
    options: uniqueOptions(options),
    multiSelect: bool(field(value, "multiSelect")) ?? false,
    allowsOther: true,
  };
  const header = text(field(value, "header"));
  if (header !== undefined) item.header = header;
  return item;
}

/// Codex: `{id, header, question, isOther, options: [{label, description}] | null}`.
/// Answers are keyed by `id`; a question with no options takes free text.
function codexItem(value: Json, index: number): Item | undefined {
  const prompt = text(field(value, "question"));
  if (prompt === undefined) return undefined;
  const rawOptions = array(field(value, "options"));
  const options: Option[] = [];
  if (rawOptions) {
    for (let i = 0; i < rawOptions.length; i += 1) {
      const option = rawOptions[i];
      const label = text(field(option, "label"));
      if (label === undefined) continue;
      const opt: Option = { id: label, label };
      const detail = text(field(option, "description"));
      if (detail !== undefined) opt.detail = detail;
      options.push(opt);
    }
  }
  const allowsOther = bool(field(value, "isOther")) ?? options.length === 0;
  const item: Item = {
    id: text(field(value, "id")) ?? `q${index}`,
    prompt,
    options: uniqueOptions(options),
    multiSelect: bool(field(value, "multiSelect")) ?? false,
    allowsOther: allowsOther || options.length === 0,
  };
  const header = text(field(value, "header"));
  if (header !== undefined) item.header = header;
  return item;
}

/// Decodes one `Option` in its Codable form; undefined when a required field is missing.
function decodeOption(value: Json): Option | undefined {
  if (!isObject(value)) return undefined;
  const id = string(value.id);
  const label = string(value.label);
  const detail = value.detail;
  const preview = value.preview;
  if (id === undefined || label === undefined) return undefined;
  if (detail !== undefined && detail !== null && typeof detail !== "string") return undefined;
  let decodedPreview: Preview | undefined;
  if (preview !== undefined && preview !== null) {
    if (!isObject(preview)) return undefined;
    const previewText = string(preview.text);
    const format = preview.format;
    if (previewText === undefined || typeof format !== "string" || !PREVIEW_FORMAT_SET.has(format)) return undefined;
    decodedPreview = { text: previewText, format: format as PreviewFormat };
  }
  const out: Option = { id, label };
  if (typeof detail === "string") out.detail = detail;
  if (decodedPreview !== undefined) out.preview = decodedPreview;
  return out;
}

/// Decodes one `Item` in its Codable form: `multiSelect` defaults to false and `allowsOther` to
/// true when absent, so other writers (the daemon, the web gallery) may omit them.
function decodeItem(value: Json): Item | undefined {
  if (!isObject(value)) return undefined;
  const id = string(value.id);
  const prompt = string(value.prompt);
  const header = value.header;
  const rawOptions = value.options;
  const multiSelect = value.multiSelect;
  const allowsOther = value.allowsOther;
  if (id === undefined || prompt === undefined) return undefined;
  if (header !== undefined && header !== null && typeof header !== "string") return undefined;
  if (rawOptions !== undefined && rawOptions !== null && !Array.isArray(rawOptions)) return undefined;
  if (multiSelect !== undefined && multiSelect !== null && typeof multiSelect !== "boolean") return undefined;
  if (allowsOther !== undefined && allowsOther !== null && typeof allowsOther !== "boolean") return undefined;
  const options: Option[] = [];
  if (Array.isArray(rawOptions)) {
    for (let i = 0; i < rawOptions.length; i += 1) {
      const decoded = decodeOption(rawOptions[i]);
      if (!decoded) return undefined;
      options.push(decoded);
    }
  }
  const item: Item = {
    id,
    prompt,
    options,
    multiSelect: typeof multiSelect === "boolean" ? multiSelect : false,
    allowsOther: typeof allowsOther === "boolean" ? allowsOther : true,
  };
  if (typeof header === "string") item.header = header;
  return item;
}

/// The daemon's normalized shape: `{harness, agent, items: [Item]}`. All items decode or none.
function normalizedItems(value: Json): Item[] | undefined {
  const items = array(field(value, "items"));
  if (!items) return undefined;
  const decoded: Item[] = [];
  for (let i = 0; i < items.length; i += 1) {
    const next = decodeItem(items[i]);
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
  const toolCallId = string(field(toolCall, "toolCallId"));
  let answerOption: string | undefined;
  let rejectOption: string | undefined;
  for (let i = 0; i < options.length; i += 1) {
    const option = options[i]!;
    if (answerOption === undefined && option.kind === "allow_once") answerOption = option.id;
    else if (rejectOption === undefined && option.kind === "reject_once") rejectOption = option.id;
  }
  const makeQuestion = (harness: Harness, agentName: string | undefined, items: Item[]): AgentQuestion => {
    const source: Source = { harness, session, permission: permissionId };
    if (toolCallId !== undefined) source.toolCall = toolCallId;
    if (answerOption !== undefined) source.answerOption = answerOption;
    if (rejectOption !== undefined) source.rejectOption = rejectOption;
    if (agentName !== undefined) source.agentName = agentName;
    return {
      id: permissionId,
      source,
      items,
      state: { kind: "pending" },
    };
  };

  const normalized = at3(toolCall, "_meta", "acpmux", "question");
  if (normalized !== undefined) {
    const items = normalizedItems(normalized);
    if (items && items.length > 0) {
      const named = string(field(normalized, "harness"));
      const harness: Harness = named !== undefined && HARNESS_SET.has(named) ? (named as Harness) : "acp";
      return makeQuestion(harness, text(field(normalized, "agent")), items);
    }
  }
  const claudeTool = string(at3(toolCall, "_meta", "claude", "tool"));
  const questions = array(field(input, "questions"));
  let isCodex = at2(toolCall, "_meta", "codex") !== undefined;
  if (!isCodex && questions) {
    for (let i = 0; i < questions.length; i += 1) {
      if (text(field(questions[i], "id")) !== undefined) {
        isCodex = true;
        break;
      }
    }
  }
  if (claudeTool === "AskUserQuestion" || (questions !== undefined && questions.length > 0 && !isCodex)) {
    const items: Item[] = [];
    if (questions) {
      for (let i = 0; i < questions.length; i += 1) {
        const item = claudeItem(questions[i], i);
        if (item) items.push(item);
      }
    }
    return items.length > 0 ? makeQuestion("claude", "Claude Code", items) : undefined;
  }
  if (isCodex) {
    const items: Item[] = [];
    if (questions) {
      for (let i = 0; i < questions.length; i += 1) {
        const item = codexItem(questions[i], i);
        if (item) items.push(item);
      }
    }
    return items.length > 0 ? makeQuestion("codex", "Codex", items) : undefined;
  }
  const interactive =
    bool(at3(toolCall, "_meta", "acpmux", "interactive")) === true ||
    bool(at3(toolCall, "_meta", "claude", "interactive")) === true;
  if (!interactive || options.length === 0) return undefined;
  const prompt = text(field(toolCall, "title")) ?? "";
  const choices: Option[] = [];
  for (let i = 0; i < options.length; i += 1) {
    const option = options[i]!;
    choices.push({ id: option.id, label: option.name });
  }
  return makeQuestion("acp", undefined, [
    { id: "q0", prompt, options: choices, multiSelect: false, allowsOther: false },
  ]);
}

// MARK: Answers (AgentQuestionAnswer.swift)

/// Checks `answer` against its question. An item is answered by exactly one option or Other
/// text (single select), or by one or more options plus optional Other text (multi-select).
export function answerProblems(question: AgentQuestion, answer: Answer): Problem[] {
  if (!isPending(question)) return [{ kind: "notPending" }];
  const items = question.items;
  const itemCount = items.length;
  const selections = answer.selections;
  const unknownItems: string[] = [];
  if (itemCount <= 4) {
    for (const key in selections) {
      if (!Object.hasOwn(selections, key)) continue;
      let found = false;
      for (let i = 0; i < itemCount; i += 1) {
        if (items[i]!.id === key) {
          found = true;
          break;
        }
      }
      if (!found) unknownItems.push(key);
    }
  } else {
    const itemIds = new Set<string>();
    for (let i = 0; i < itemCount; i += 1) itemIds.add(items[i]!.id);
    for (const key in selections) {
      if (Object.hasOwn(selections, key) && !itemIds.has(key)) unknownItems.push(key);
    }
  }
  if (unknownItems.length > 1) unknownItems.sort();
  const problems: Problem[] = [];
  for (let i = 0; i < unknownItems.length; i += 1) {
    problems.push({ kind: "unknownItem", item: unknownItems[i]! });
  }
  for (let i = 0; i < itemCount; i += 1) {
    const item = items[i]!;
    const chosen = selections[item.id];
    if (selectionIsEmpty(chosen)) {
      problems.push({ kind: "unanswered", item: item.id });
      continue;
    }
    const optionIDs = chosen!.optionIDs;
    if (optionIDs.length > 0) {
      if (optionIDs.length > 2 && item.options.length > 4) {
        const optionIds = new Set<string>();
        for (let j = 0; j < item.options.length; j += 1) optionIds.add(item.options[j]!.id);
        for (let j = 0; j < optionIDs.length; j += 1) {
          const option = optionIDs[j]!;
          if (!optionIds.has(option)) problems.push({ kind: "unknownOption", item: item.id, option });
        }
      } else {
        for (let j = 0; j < optionIDs.length; j += 1) {
          const option = optionIDs[j]!;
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
    if (chosen!.other && !item.allowsOther) problems.push({ kind: "otherNotAllowed", item: item.id });
    if (!item.multiSelect && optionIDs.length + (chosen!.other ? 1 : 0) > 1)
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
      const out: QuestionReply = { session, permissionId: permission };
      if (optionId !== undefined) out.optionId = optionId;
      return out;
    }
    case "claude":
    case "chief": {
      // Claude Code reads `answers` keyed by question text; several choices are one
      // comma-separated string.
      const answers: Record<string, string> = {};
      for (let i = 0; i < question.items.length; i += 1) {
        const item = question.items[i]!;
        answers[item.prompt] = labels(item, answer.selections[item.id]).join(", ");
      }
      const sent: QuestionReply = {
        session,
        permissionId: permission,
        optionId: answerOption ?? "allow_once",
        answers,
      };
      // Only Claude Code reads annotations; the Chief's answers stay as they were.
      if (harness === "claude") {
        const annotations = chosenPreviews(question, answer);
        if (annotations) sent.annotations = annotations;
      }
      return sent;
    }
    case "codex": {
      // Codex reads `{id: {answers: [String]}}`.
      const answers: Record<string, { answers: string[] }> = {};
      for (let i = 0; i < question.items.length; i += 1) {
        const item = question.items[i]!;
        answers[item.id] = { answers: labels(item, answer.selections[item.id]) };
      }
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
  return rejectOption !== undefined
    ? { session, permissionId: permission, optionId: rejectOption }
    : { session, permissionId: permission };
}

/// The `_acpmux/permission_respond` params of a reply.
export function replyParams(sent: QuestionReply): Record<string, unknown> {
  const params: Record<string, unknown> = {
    sessionId: sent.session,
    permissionId: sent.permissionId,
  };
  if (sent.optionId !== undefined) params.optionId = sent.optionId;
  if (sent.answers !== undefined) params.answers = sent.answers;
  if (sent.annotations !== undefined) params.annotations = sent.annotations;
  return params;
}

/// The chosen labels of one item, joined: "OAuth, Passkeys".
export const itemAnswerText = (item: Item, answer: Answer): string =>
  labels(item, answer.selections[item.id]).join(", ");

/// One line per item for the answered card and notifications: "Auth method: OAuth, Passkeys".
export function summaryLines(question: AgentQuestion, answer: Answer): string[] {
  const items = question.items;
  const out: string[] = [];
  for (let i = 0; i < items.length; i += 1) {
    const item = items[i]!;
    out.push(`${item.header ?? item.prompt}: ${itemAnswerText(item, answer)}`);
  }
  return out;
}
