// The global inbox on a new chat's home (Leo 2026-10-26: "I don't want to dig through every single
// puzzle thing, like find the needle in the haystack"): every ask waiting on the person, from every
// chat this pane's acpmux watches, answered in place. It replaces the home's "Needs input" list,
// which only named the chats and sent the person into each one to find its ask.
//
// The rows are Needs you's items (needsYou/model.ts): one per pending request acpmux reports, keyed
// by its permission id, so a row leaves as soon as acpmux says the ask was answered, wherever it
// was answered, and a chat that waits with no ask the page can read (a chat on another computer)
// is still one row, which opens it. An approval's Allow once and Deny answer it here, under the
// command or details it asks about; the first such row also takes the permission shortcuts (⌥⌘1,
// ⌥⌘3) unless the home's own chat shows a card that takes them. A refused answer says so on its
// row, and the row answers again.
import { memo, useCallback, useEffect, useRef, useState, useLayoutEffect } from "react";
import { useStableCallback } from "./stableCallback";

import { SessionMark } from "../shared/AgentMark";
import { useLabelClock } from "./clock";
import { age, nextAge } from "./homeListsModel";
import { type StringKey, useT } from "./i18n";
import { askText } from "./needsYou/needsYouModel";
import { sameItemRowProps } from "./needsYou/rowProps";
import type { NeedsYouAnswer, NeedsYouItem, NeedsYouKind } from "./needsYou/model";
import { PermissionActionButton } from "./PermissionCard";
import { recommendedLabel } from "./question/model";
import { sessionIndex } from "./sessionIndex";
import { type AcpmuxSessionEntry, projectLabel } from "./sessionList";
import { SHORTCUT_ACTIONS, useShortcut } from "./shortcuts";
import { type HomeInboxOutcome, inlineAnswers } from "./homeInboxModel";
import { pressToOpen } from "../../ui/pressToOpen";
import { WithFacts } from "./chips/FactsHoverCard";

/// How the inbox lays its rows out: each ask with its chat under it and its answers (`list`, the
/// home's), one line per ask with its answers at its end (`compact`), or under its chat's folder
/// (`grouped`). The gallery shows all three.
export type HomeInboxLook = "list" | "compact" | "grouped";

export type HomeInboxActions = {
  /// Answers `item` with `choice`; rejects when it was refused.
  answer(item: NeedsYouItem, choice: NeedsYouAnswer): Promise<HomeInboxOutcome>;
  /// Opens the chat the ask is in.
  open(item: NeedsYouItem): void;
};

const KINDS: Record<NeedsYouKind, StringKey> = {
  approval: "needsYou.kind.approval",
  decision: "needsYou.kind.decision",
  verify: "needsYou.kind.verify",
  held: "needsYou.kind.held",
  input: "needsYou.kind.input",
  tab: "needsYou.kind.tab",
};

const EMPTY_SENT_SET: ReadonlySet<string> = new Set();

export function HomeInbox({
  items,
  sessions,
  actions,
  look = "list",
  shortcuts = true,
}: {
  /// The asks, newest first, without the home's own chat.
  items: readonly NeedsYouItem[];
  sessions: readonly AcpmuxSessionEntry[];
  actions: HomeInboxActions;
  look?: HomeInboxLook;
  /// False when something else on the page takes the permission shortcuts.
  shortcuts?: boolean;
}) {
  const t = useT();
  // Asks answered here, hidden until acpmux's change takes them off the list.
  const [sent, setSent] = useState<ReadonlySet<string>>(EMPTY_SENT_SET);
  let shown: readonly NeedsYouItem[];
  if (sent.size === 0) {
    shown = items;
  } else {
    const filtered: NeedsYouItem[] = [];
    for (let i = 0; i < items.length; i += 1) {
      const item = items[i]!;
      if (!sent.has(item.id)) filtered.push(item);
    }
    shown = filtered;
  }
  // The list's shared id map (sessionIndex.ts), not one of its own per draw.
  const byId = sessionIndex(sessions);
  // The first row an answer can be given on takes the keys.
  // A question's choices take no permission shortcut: only an allow or a deny does.
  let keyed: string | undefined;
  if (shortcuts) {
    for (let i = 0; i < shown.length && keyed === undefined; i += 1) {
      const item = shown[i]!;
      const candidateAnswers = inlineAnswers(item);
      for (let j = 0; j < candidateAnswers.length; j += 1) {
        if (candidateAnswers[j]!.tone !== "choice") {
          keyed = item.id;
          break;
        }
      }
    }
  }
  // One answer and open for every row, calling what `actions` holds now: a parent's new `actions`
  // draws no row.
  const answer = useStableCallback((item: NeedsYouItem, choice: NeedsYouAnswer) => actions.answer(item, choice));
  const open = useStableCallback((item: NeedsYouItem) => actions.open(item));
  const onAnswered = useCallback(
    (id: string) =>
      setSent((before) => {
        if (before.has(id)) return before;
        const next = new Set(before);
        next.add(id);
        return next;
      }),
    [],
  );
  const onRefused = useCallback(
    (id: string) =>
      setSent((before) => {
        if (!before.has(id)) return before;
        if (before.size === 1) return EMPTY_SENT_SET;
        const next = new Set(before);
        next.delete(id);
        return next;
      }),
    [],
  );
  if (shown.length === 0) return null;
  // Each row gets its own data and the shared callbacks, never a closure of its own, so one ask's
  // change, the keys moving or a minute passing draws only the rows it changes.
  const row = (item: NeedsYouItem) => {
    const session = byId.get(item.sessionId);
    return (
      <InboxRow
        key={item.id}
        item={item}
        cwd={session?.cwd}
        machine={session?.peer ? session.host || session.peer : undefined}
        look={look}
        keyed={item.id === keyed}
        answer={answer}
        open={open}
        onAnswered={onAnswered}
        onRefused={onRefused}
      />
    );
  };
  const label = t("needsYou.title");
  return (
    <section className="acpmux-home-list acpmux-home-inbox" data-look={look} aria-label={label}>
      <h3 className="acpmux-home-label">
        {label}
        <span className="acpmux-home-inbox-count">{shown.length}</span>
      </h3>
      {look === "grouped" ? (
        groups(shown, byId, t).map(([folder, rows]) => (
          <section key={folder} className="acpmux-home-inbox-group" aria-label={folder}>
            <h4 className="acpmux-home-inbox-folder">{folder}</h4>
            <ul>{rows.map(row)}</ul>
          </section>
        ))
      ) : (
        <ul>{shown.map(row)}</ul>
      )}
    </section>
  );
}

/// The asks by their chat's folder, in the order each folder's newest ask came.
function groups(
  items: readonly NeedsYouItem[],
  byId: Pick<ReadonlyMap<string, AcpmuxSessionEntry>, "get">,
  t: ReturnType<typeof useT>,
): [string, NeedsYouItem[]][] {
  const folders = new Map<string, NeedsYouItem[]>();
  const out: [string, NeedsYouItem[]][] = [];
  for (let i = 0; i < items.length; i += 1) {
    const item = items[i]!;
    const folder = projectLabel(byId.get(item.sessionId)?.cwd, t);
    let list = folders.get(folder);
    if (!list) {
      list = [];
      folders.set(folder, list);
      out.push([folder, list]);
    }
    list.push(item);
  }
  return out;
}

/// One ask. Its own component, drawn again only when its props change: its item by value, the rest
/// by identity (needsYou/rowProps.ts).
const InboxRow = memo(function InboxRow({
  item,
  cwd,
  machine,
  look,
  keyed,
  answer: send,
  open,
  onAnswered,
  onRefused,
}: {
  item: NeedsYouItem;
  /// The asking chat's folder.
  cwd: string | undefined;
  /// The computer the chat runs on, when it is another one.
  machine: string | undefined;
  look: HomeInboxLook;
  /// This row takes the permission shortcuts.
  keyed: boolean;
  answer: HomeInboxActions["answer"];
  open: HomeInboxActions["open"];
  onAnswered(id: string): void;
  onRefused(id: string): void;
}) {
  const t = useT();
  const [sending, setSending] = useState<string>();
  const [failed, setFailed] = useState(false);
  // Set before the answer goes out, so a second click or key in the same tick sends nothing.
  const inFlight = useRef(false);
  const answers = inlineAnswers(item);
  let allow: NeedsYouAnswer | undefined;
  let deny: NeedsYouAnswer | undefined;
  // A one-pick question's choices, answered here as its card would (homeInboxModel.ts `replyElsewhere`).
  const choices: NeedsYouAnswer[] = [];
  for (let i = 0; i < answers.length; i += 1) {
    const candidate = answers[i]!;
    if (candidate.tone === "allow") {
      if (!allow) allow = candidate;
    } else if (candidate.tone === "deny") {
      if (!deny) deny = candidate;
    } else if (candidate.tone === "choice") {
      choices.push(candidate);
    }
  }
  const answer = (choice: NeedsYouAnswer) => {
    if (inFlight.current) return;
    inFlight.current = true;
    setSending(choice.id);
    setFailed(false);
    let reply: Promise<HomeInboxOutcome>;
    try {
      reply = Promise.resolve(send(item, choice));
    } catch (error) {
      reply = Promise.reject(error);
    }
    reply.then(
      (outcome) => {
        if (outcome === "answered") return onAnswered(item.id);
        inFlight.current = false;
        setSending(undefined);
      },
      () => {
        inFlight.current = false;
        setSending(undefined);
        setFailed(true);
        onRefused(item.id);
      },
    );
  };
  const allowShortcut = useShortcut(SHORTCUT_ACTIONS.permissionAllowOnce);
  const denyShortcut = useShortcut(SHORTCUT_ACTIONS.permissionDeny);
  // The app's permission shortcuts arrive as page events; read the row's answer at the key.
  const onKey = useRef<(choice?: NeedsYouAnswer) => void>(() => undefined);
  useLayoutEffect(() => {
    onKey.current = (choice) => choice && answer(choice);
  });
  useEffect(() => {
    if (!keyed) return;
    const events = [
      ["cmux-acpmux-permissionAllowOnce", () => onKey.current(allow)],
      ["cmux-acpmux-permissionDeny", () => onKey.current(deny)],
    ] as const;
    for (const [event, handler] of events) window.addEventListener(event, handler);
    return () => {
      for (const [event, handler] of events) window.removeEventListener(event, handler);
    };
  }, [keyed, allow, deny]);
  const project = cwd ? projectLabel(cwd, t) : undefined;
  const ask = askText(item, t);
  const chat = item.who.chief ? t("needsYou.chief") : item.who.name;
  let where = chat || "";
  if (look !== "grouped" && project) where = where ? `${where} · ${project}` : project;
  if (machine) where = where ? `${where} · ${machine}` : machine;
  return (
    <li
      className="acpmux-home-inbox-row"
      data-kind={item.kind}
      data-question={item.question ? "" : undefined}
      data-sending={sending ? "" : undefined}
    >
      <button
        type="button"
        className="acpmux-home-inbox-open"
        aria-label={`${ask}, ${where}`}
        {...pressToOpen(() => open(item))}
      >
        <span className="acpmux-home-inbox-mark">
          <SessionMark icon={item.who.icon} agent={item.who.harness} size={14} reserve />
        </span>
        <span className="acpmux-home-inbox-text">
          <span className="acpmux-home-inbox-ask">{ask}</span>
          {/* A long command or path ends in an ellipsis: hovering it shows the whole text (c0ecbb88 took its
              title; WithFacts is where a row's cut text shows, a1e7752). */}
          {item.detail && (
            <WithFacts facts={[{ value: item.detail, code: !!item.command }]}>
              {(facts) => (
                <span {...facts} className="acpmux-home-inbox-detail" data-code={item.command ? "" : undefined}>
                  {item.detail}
                </span>
              )}
            </WithFacts>
          )}
          {look !== "compact" && (
            <span className="acpmux-home-inbox-where">
              <span className="acpmux-home-inbox-kind">{t(KINDS[item.kind])}</span>
              {where && ` · ${where}`}
            </span>
          )}
        </span>
        {item.at !== undefined && <HomeAge at={item.at} />}
      </button>
      {answers.length > 0 && (
        <fieldset
          className="acpmux-home-inbox-answers"
          aria-label={
            ask
              ? item.detail
                ? chat
                  ? `${ask}, ${item.detail}, ${chat}`
                  : `${ask}, ${item.detail}`
                : chat
                  ? `${ask}, ${chat}`
                  : ask
              : item.detail
                ? chat
                  ? `${item.detail}, ${chat}`
                  : item.detail
                : chat || ""
          }
        >
          {allow && (
            <PermissionActionButton
              label={t("permission.allowOnce")}
              shortcut={keyed ? allowShortcut : undefined}
              className="acpmux-home-inbox-answer"
              data-tone="allow"
              disabled={sending !== undefined}
              aria-busy={sending === allow.id}
              onClick={() => answer(allow)}
            />
          )}
          {deny && (
            <PermissionActionButton
              label={t("permission.deny")}
              shortcut={keyed ? denyShortcut : undefined}
              className="acpmux-home-inbox-answer"
              data-tone="deny"
              disabled={sending !== undefined}
              aria-busy={sending === deny.id}
              onClick={() => answer(deny)}
            />
          )}
          {choices.map((choice) => {
            const { label, recommended } = recommendedLabel(choice.label);
            return (
              <button
                key={choice.id}
                type="button"
                className="acpmux-home-inbox-answer"
                data-tone="choice"
                data-recommended={recommended || undefined}
                disabled={sending !== undefined}
                aria-busy={sending === choice.id}
                onClick={() => answer(choice)}
              >
                {label}
                {recommended && <span className="acpmux-home-inbox-recommended">{t("hat.questions.recommended")}</span>}
              </button>
            );
          })}
        </fieldset>
      )}
      {failed && (
        <p className="acpmux-home-inbox-error" role="alert">
          {t("permission.error.refused")}
        </p>
      )}
    </li>
  );
}, sameItemRowProps);

/// A home row's age ("5m ago"), on the pane's shared clock: it wakes only at a minute its text
/// changes, and a tick draws this label, not its row.
export function HomeAge({ at }: { at: number }) {
  const t = useT();
  const now = useLabelClock(at, nextAge);
  const when = age(at, now, t);
  return when ? <span className="acpmux-home-meta">{when}</span> : null;
}
