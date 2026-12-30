/// The chat's Customize bar, as data: what `cmux --json customize status` says (cmux-customize
/// `Status`, cli/customize/render.rs `status_json`) turned into what the bar shows. The verbs it runs
/// are the CLI's own (`cmux.customize.run`, CmuxNextApps CustomizeChatPage.swift), so nothing here
/// decides what a preview, an apply or an undo is: it only reads the answer.

/// The parts a customization changes (cmux-customize `tree.rs` `Part`, kebab case on the wire).
export const CUSTOMIZE_PARTS = ["settings", "keybindings", "themes", "views", "styles", "automations"] as const;
export type CustomizePart = (typeof CUSTOMIZE_PARTS)[number];

export type CustomizeProblem = { path: string; line?: number; message: string };

export type CustomizeBarState =
  /** Nothing is previewing: what is live is what is applied. */
  | { kind: "idle"; generation?: number }
  /** A draft is live in the window and not yet applied. */
  | {
      kind: "preview";
      /** The newest ask, in the person's words; empty for a hand edit. */
      wish: string;
      /** The parts the preview changes, in `CUSTOMIZE_PARTS` order. */
      parts: CustomizePart[];
      files: number;
      /** A file the person edited by hand since the agent's last turn. */
      byHand: boolean;
      problems: CustomizeProblem[];
      canApply: boolean;
      /** The applied generation the draft sits on. */
      generation?: number;
    };

/** The verbs the bar runs (CustomizeChatPage.verbs). */
export type CustomizeVerb = "status" | "apply" | "discard" | "rollback" | "save";

function record(value: unknown): Record<string, unknown> | undefined {
  return value && typeof value === "object" && !Array.isArray(value) ? (value as Record<string, unknown>) : undefined;
}

const PART_BIT = new Map<string, number>(CUSTOMIZE_PARTS.map((part, idx) => [part, 1 << idx]));

/** The message of a refusal (`{code, message}`, or `{error: {code, message}}`), else undefined. */
export function refusalMessage(answer: unknown): string | undefined {
  const top = record(answer);
  const error = record(top?.error) ?? (typeof top?.code === "string" ? top : undefined);
  if (!error) return undefined;
  return typeof error.message === "string" && error.message.trim() ? error.message : String(error.code ?? "");
}

/** The bar's state for a status answer; a refusal or a shape it cannot read is `idle`. */
export function barState(answer: unknown): CustomizeBarState {
  // `brief` and an ask answer carry the status under `status`.
  const top = record(answer);
  const nestedStatus = record(top?.status);
  const status = nestedStatus && !Array.isArray(top?.changes) ? nestedStatus : top;
  if (!status || refusalMessage(status) !== undefined) return { kind: "idle" };
  const current = record(status.current);
  const generation = typeof current?.n === "number" ? current.n : undefined;
  let files = 0;
  let byHand = false;
  let partMask = 0;
  if (Array.isArray(status.changes)) {
    for (let i = 0; i < status.changes.length; i += 1) {
      const change = record(status.changes[i]);
      if (!change) continue;
      files += 1;
      if (!byHand && change.by_hand === true) byHand = true;
      if (typeof change.part === "string") {
        const bit = PART_BIT.get(change.part);
        if (bit !== undefined) partMask |= bit;
      }
    }
  }
  if (files === 0) return generation === undefined ? { kind: "idle" } : { kind: "idle", generation };
  const draft = record(status.draft);
  const asks = Array.isArray(draft?.asks) ? (draft.asks as unknown[]) : undefined;
  const last = asks && asks.length > 0 ? record(asks[asks.length - 1]) : undefined;
  const problems: CustomizeProblem[] = [];
  if (Array.isArray(status.problems)) {
    for (let i = 0; i < status.problems.length; i += 1) {
      const p = record(status.problems[i]);
      if (!p || typeof p.message !== "string") continue;
      const problem: CustomizeProblem = {
        path: typeof p.path === "string" ? p.path : "",
        message: p.message,
      };
      if (typeof p.line === "number") problem.line = p.line;
      problems.push(problem);
    }
  }
  const parts: CustomizePart[] = [];
  if (partMask !== 0) {
    for (let i = 0; i < CUSTOMIZE_PARTS.length; i += 1) {
      if ((partMask & (1 << i)) !== 0) parts.push(CUSTOMIZE_PARTS[i]!);
    }
  }
  const preview: Extract<CustomizeBarState, { kind: "preview" }> = {
    kind: "preview",
    wish: typeof last?.text === "string" ? last.text.trim() : "",
    parts,
    files,
    byHand,
    problems,
    canApply: status.can_apply !== false && problems.length === 0,
  };
  if (generation !== undefined) preview.generation = generation;
  return preview;
}

/** A profile name the CLI takes (CustomizeChatPage.isProfileName): what a typed name becomes. */
const WS_RUN_RE = /\s+/g;
const INVALID_PROFILE_CHAR_RE = /[^a-z0-9_-]/g;
const LEADING_SEP_RE = /^[-_]+/;

export function profileName(typed: string): string | undefined {
  const name = typed
    .trim()
    .toLowerCase()
    .replace(WS_RUN_RE, "-")
    .replace(INVALID_PROFILE_CHAR_RE, "")
    .replace(LEADING_SEP_RE, "")
    .slice(0, 64);
  return name ? name : undefined;
}
