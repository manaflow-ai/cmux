// The store's rows as the view's rows (decision 233): a copy by the field table (FIELDS.md), with no
// logic beyond the kind map (`row.kind`, and `body.notice` for a notice). A page-made field is a pure
// function of one row's own fields, of the turn's group row (home b) or of homes d to g, and is
// read with v1's own readers so both draw the same. A field the wire does not carry yet is on
// `notYet.ts` and is left out here, never guessed: the view draws v1's empty state for it.
// The started chats' cards (decision 241) are placed by the view over these rows from the chat list
// (App.tsx `withStartedSessions`), as with v1.
import { permissionFromMessage } from "../permissionMessage";
import { mergeToolItem, textFromContent } from "../toolActivity";
import { harnessModeName } from "../harnessModes";
import { translate } from "../i18n";
import type { AcpmuxActivity, AcpmuxRow, QueuedPrompt } from "../model";
import { answeredBy } from "../multiplayer/participants";
import { DECISION_TEXT, PERMISSION_RECORD, type PermissionDecision } from "../permissions/record";
import type { IncomingContext } from "../conversation/incomingMessage";
import { type UserBody, userPrompt } from "./incoming";
import type { ChatRowEntry, ChatRowsSnapshot } from "./store";
import type { ChatRow } from "./wire";

/// What the page knows of the chat beside its rows: its id (home g), its harness from the list
/// summary (home e, for a mode's name), and the chat list (home g, for a message's addressee).
export type ChatRowsContext = {
  sessionId: string;
  family?: string;
  harness?: string;
  incoming?: IncomingContext;
};

/// The view's rows, queue and paging state from one snapshot.
export type AdaptedChat = {
  rows: AcpmuxRow[];
  tailTurnId?: string;
  queue: QueuedPrompt[];
  canLoadOlder: boolean;
};

/// One snapshot's view, adapted whole: the parity test's reading. A page adapts through a
/// `ChatAdapter`, which keeps the rows that did not change.
export function adaptChat(snapshot: ChatRowsSnapshot, context: ChatRowsContext): AdaptedChat {
  return new ChatAdapter(context).adapt(snapshot);
}

type RowProjection = Pick<AdaptedChat, "rows" | "tailTurnId">;

/// One chat's snapshots adapted in turn. A row is adapted again only when its row changed (the
/// store keeps an unchanged row's object) or, for a turn's end, its group row did; every other row
/// keeps its view rows' objects, so the view's turn shaping (`turnViewFrom`) keeps the turns before
/// the first changed one. A new context is a new adapter.
export class ChatAdapter {
  #made = new WeakMap<ChatRow, { group: ChatRow | undefined; rows: AcpmuxRow[] }>();
  /// The harness the made rows were adapted under. The page's context reads it from the chat list
  /// as each row is adapted, so a chat chosen before its list row is known learns it later: then
  /// every made row goes, and a decided ask's mode is named by that harness.
  #harness: string | undefined;
  // Kept chat adapters outlive their full windows. Weak keys avoid retaining discarded rows.
  #projected = new WeakMap<ChatRowsSnapshot["rows"], WeakMap<ChatRowsSnapshot["apart"], RowProjection>>();

  constructor(readonly context: ChatRowsContext) {}

  adapt(snapshot: ChatRowsSnapshot): AdaptedChat {
    const harness = this.context.harness;
    if (harness !== this.#harness) {
      this.#harness = harness;
      this.#made = new WeakMap();
      this.#projected = new WeakMap();
    }
    const { rows, tailTurnId } = this.project(snapshot);
    const entries = snapshot.queue.entries;
    const queue: QueuedPrompt[] = [];
    for (let i = 0; i < entries.length; i += 1) {
      const entry = entries[i]!;
      // A cut entry's whole text is a `prompt:<id>` blob once read.
      const whole = snapshot.bodies.get(`prompt:${entry.id}`);
      queue.push({ id: entry.id, prompt: typeof whole === "string" ? whole : entry.text });
    }
    return {
      rows,
      tailTurnId,
      queue,
      canLoadOlder: snapshot.canLoadOlder,
    };
  }

  private project(snapshot: ChatRowsSnapshot): RowProjection {
    // Queue and paging-only publications retain both source arrays. The group lookup and
    // projection are unchanged too, so skip the historical rows and keep their array identity.
    let byApart = this.#projected.get(snapshot.rows);
    const previous = byApart?.get(snapshot.apart);
    if (previous) return previous;
    const held = new Map<number, ChatRow>();
    for (let i = 0; i < snapshot.rows.length; i += 1) {
      const entry = snapshot.rows[i]!;
      if (entry.row) held.set(entry.id, entry.row);
    }
    for (let i = 0; i < snapshot.apart.length; i += 1) {
      const entry = snapshot.apart[i]!;
      if (entry.row) held.set(entry.id, entry.row);
    }
    const rows: AcpmuxRow[] = [];
    let tailTurnId: string | undefined;
    const append = (entries: readonly ChatRowEntry[]) => {
      for (let i = 0; i < entries.length; i += 1) {
        const entry = entries[i]!;
        const row = entry.row;
        if (!row) continue;
        // A turn's end and its replies read their group row (the turn header): its time, calls, start.
        const group = (row.kind === "notice" || row.kind === "text") && row.group ? held.get(row.group) : undefined;
        let made = this.#made.get(row);
        if (!made || made.group !== group) {
          made = { group, rows: adaptRow(entry, held, this.context) };
          this.#made.set(row, made);
        }
        if (made.rows.length) tailTurnId = row.turn === undefined ? undefined : String(row.turn);
        for (let m = 0; m < made.rows.length; m += 1) rows.push(made.rows[m]!);
      }
    };
    append(snapshot.rows);
    append(snapshot.apart);
    const projected = { rows, tailTurnId };
    if (!byApart) {
      byApart = new WeakMap();
      this.#projected.set(snapshot.rows, byApart);
    }
    byApart.set(snapshot.apart, projected);
    return projected;
  }
}

/// One held row as the view's rows: none for a group row (the turn's shape reads it) or a hole.
export function adaptRow(
  entry: ChatRowEntry,
  held: ReadonlyMap<number, ChatRow>,
  context: ChatRowsContext,
): AcpmuxRow[] {
  const row = entry.row;
  if (!row) return [];
  const body = (row.body ?? {}) as Record<string, any>;
  const id = `row-${row.id}`;
  const version = row.rev;
  const at = row.at * 1000;
  switch (row.kind) {
    case "user": {
      const adapted: AcpmuxRow = {
        id,
        version,
        at,
        kind: "user",
        ...userPrompt(body as UserBody, context.incoming),
      };
      if (row.turn !== undefined) adapted.turnId = String(row.turn);
      // A steer waits while its row is open (the translate contract keeps it open until read).
      if (body.steer) adapted.steer = row.open ? "waiting" : "landed";
      if (body.continues) adapted.continues = true;
      if (body.steerPromptId) adapted.steerPromptId = body.steerPromptId;
      if (body.promptId) adapted.promptId = body.promptId;
      if (body.inlineParts?.length) adapted.inlineParts = body.inlineParts;
      if (body.pasted?.length) adapted.pasted = body.pasted;
      if (body.from) adapted.from = body.from;
      return [adapted];
    }
    case "text": {
      const adapted: AcpmuxRow = {
        id,
        version,
        at,
        kind: "assistant",
        text: String(body.text ?? ""),
        streaming: row.open,
      };
      const start = turnStartMs(row.group ? held.get(row.group) : undefined);
      if (start !== undefined) adapted.turnStartedAtMs = start;
      return [adapted];
    }
    case "thinking": {
      const adapted: AcpmuxRow = {
        id,
        version,
        at,
        kind: "activity",
        items: [{ kind: "thought", text: String(body.text ?? "") }],
        streaming: row.open,
      };
      if (row.group !== undefined) adapted.foldId = row.group;
      return [adapted];
    }
    case "tool": {
      const item = timed(
        mergeToolItem(undefined, body, String(body.callId ?? ""), textFromContent(body.content)),
        body,
      );
      const adapted: AcpmuxRow = {
        id,
        version,
        at,
        kind: "activity",
        toolCount: 1,
        items: [item],
        streaming: row.open,
      };
      if (row.group !== undefined) adapted.foldId = row.group;
      return [adapted];
    }
    case "notice":
      if (body.notice === "correction_unconfirmed")
        return [{ id, version, at, kind: "notice", text: translate("queue.correctionUnconfirmed") }];
      if (body.notice === "correction_incomplete")
        return [{ id, version, at, kind: "notice", text: translate("queue.correctionIncomplete") }];
      if (body.notice === "turn_result") {
        const summary = turnSummary(id, version, at, body, row.group ? held.get(row.group) : undefined);
        if (row.turn !== undefined) summary.turnId = String(row.turn);
        return [summary];
      }
      return [];
    case "ask":
      return body.ask === "permission" ? permissionRecord(id, version, at, body, context) : [];
    default:
      return [];
  }
}

/// A tool call with its row's times: the daemon dated the call's start and end (acpmux-book
/// translate/calls.rs), so the page works neither out.
function timed(item: AcpmuxActivity, body: Record<string, unknown>): AcpmuxActivity {
  const { startedAt, endedAt } = body;
  if (!item.tool || (typeof startedAt !== "number" && typeof endedAt !== "number")) return item;
  const tool = { ...item.tool };
  if (typeof startedAt === "number") tool.startedAt = startedAt;
  if (typeof endedAt === "number") tool.endedAt = endedAt;
  return { ...item, tool };
}

/// The turn's start from its group row, the turn header (`startMs`, set when the daemon bore it).
function turnStartMs(group?: ChatRow): number | undefined {
  const start = (group?.body as { startMs?: unknown } | undefined)?.startMs;
  return typeof start === "number" ? start : undefined;
}

/// The turn-end notice: its own fields, and the turn's time and calls from its group row (home b).
/// A record with no `status` ended its turn: the page reads it `completed`, as v1 does.
function turnSummary(id: string, version: number, at: number, body: Record<string, any>, group?: ChatRow): AcpmuxRow {
  const turn = (group?.body ?? {}) as { ms?: number; calls?: number };
  const out: AcpmuxRow = {
    id,
    version,
    at,
    kind: "turnSummary",
    status: typeof body.status === "string" ? body.status : "completed",
    error: typeof body.error === "string" ? body.error : undefined,
  };
  const start = turnStartMs(group);
  if (start !== undefined) out.turnStartedAtMs = start;
  if (typeof body.seq === "number") out.seq = body.seq;
  if (typeof turn.ms === "number") out.durationMs = turn.ms;
  if (typeof turn.calls === "number") out.toolCount = turn.calls;
  if (body.tokens) out.tokens = body.tokens;
  if (body.continued) out.continued = true;
  // The daemon's translator decides it (acpmux-book `end_turn`); the page only draws it.
  if (body.failedAgain) out.failedAgain = true;
  if (typeof body.errorCode === "string" && body.errorCode) out.errorCode = body.errorCode;
  if (typeof body.harness === "string" && body.harness) out.harness = body.harness;
  if (body.checkpoint) out.checkpoint = body.checkpoint;
  if (body.stopForced) out.stopForced = true;
  return out;
}

/// A permission ask's receipt (decision 245): the card's permission read from `request` by v1's
/// reader, the decision with the option and the mode named, and the receipt's words from i18n. An
/// approval reads on the call it approved (the tool row's `approved`, on `notYet` until the
/// translator writes it), never as a receipt line, as v1 draws it.
function permissionRecord(
  id: string,
  version: number,
  at: number,
  body: Record<string, any>,
  context: ChatRowsContext,
): AcpmuxRow[] {
  const decision = askDecision(body, context);
  const permission = permissionFromMessage(
    { request: body.request, permissionId: body.permissionId, turnId: body.turnId, sessionId: context.sessionId },
    context.sessionId,
  );
  if (!decision || !permission) return [];
  const approved = decision.kind === "allowed" || decision.kind === "allowedAlways" || decision.kind === "fullAccess";
  if (approved && permission.toolCallId) return [];
  const action = permission.title?.trim() || translate("permission.required");
  const out: AcpmuxRow = {
    id,
    version,
    at,
    kind: PERMISSION_RECORD,
    permission,
    decision,
    text:
      decision.kind === "fullAccess"
        ? translate(DECISION_TEXT.fullAccess, { action, mode: decision.mode })
        : translate(DECISION_TEXT[decision.kind], {
            action,
            option: decision.kind === "answered" ? decision.option : "",
          }),
  };
  const responder = answeredBy(body.answeredBy);
  if (responder) out.answeredBy = responder;
  return [out];
}

/// The row's decision as the view names it: an answered option by its name in the ask's options,
/// a mode by the harness's name for it. Undefined while the ask waits.
export function askDecision(body: Record<string, any>, context: ChatRowsContext): PermissionDecision | undefined {
  const decision = body.decision as { kind?: string; option?: string; mode?: string } | undefined;
  switch (decision?.kind) {
    case "allowed":
    case "allowedAlways":
    case "denied":
    case "cancelled":
      return { kind: decision.kind };
    case "answered": {
      const options = (body.request?.options ?? []) as { optionId?: string; name?: string }[];
      const option = options.find((candidate) => candidate.optionId === decision.option);
      return { kind: "answered", option: option?.name?.trim() || String(decision.option ?? "") };
    }
    case "fullAccess":
      return {
        kind: "fullAccess",
        mode: harnessModeName(context.family, context.harness, String(decision.mode ?? "")),
      };
    default:
      return undefined;
  }
}
