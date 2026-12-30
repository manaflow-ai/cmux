// The pane's Needs you wiring (App.tsx): the list from the snapshot, the header badge's actions,
// and the transcript's Needs your input pill, which share one list and one way to answer.
import { useMemo, useRef } from "react";
import { answerFromHome, replyElsewhere } from "../homeInboxModel";
import { revealTurnWhenShown } from "../links";
import type { AcpmuxSnapshot } from "../model";
import { reply, replyParams, selection, type QuestionReply } from "../question/model";
import { ATTENTION_OPEN_OP, useAttentionTabs } from "./attentionTabs";
import type { AttentionTab } from "./attentionTabs";
import { askContext } from "./context";
import { type TranscriptNeedsYou } from "./JumpPill";
import { nextAsk, needsYouPillOn, pillAsks } from "./jumpPillModel";
import { needsYouItems, type NeedsYouAnswer, type NeedsYouItem } from "./model";
import { findSession } from "../sessionIndex";
import { needsYouMode, type NeedsYouActions, type NeedsYouMode, type NeedsYouPlace } from "./needsYouModel";
import { focusRoute } from "../../../ui/focusRoute";
import { isPageHidden } from "../../../ui/visibleInterval";

type CallNative = <T>(method: string, params?: Record<string, unknown>) => Promise<T>;

const EMPTY_NEEDS_YOU_ITEMS: NeedsYouItem[] = [];
const EMPTY_ASKS: NonNullable<AcpmuxSnapshot["asks"]> = [];
const EMPTY_THERE: { turnId?: string; ask?: string } = {};
const SWALLOW = () => undefined;

/// What an answer sends: a held pair's Resume, a question's choice in its harness's shape, or a
/// permission's option. Every answer goes through the page's own `chat.permission` action, the
/// path the ask's card uses (its gesture ticket included), with the ask's chat named.
export function answerParams(
  item: NeedsYouItem,
  choice: NeedsYouAnswer,
): { method: string; params: Record<string, unknown> } | undefined {
  // A guest's held prompt is answered on its card only (Review goes there): nothing to send.
  if (item.kind === "held" && item.promptId) return undefined;
  if (item.kind === "held")
    return item.peer ? { method: "chat.agentPair.resume", params: { peer: item.peer } } : undefined;
  if (!item.permissionId) return undefined;
  if (item.question) {
    const first = item.question.items[0];
    if (!first) return undefined;
    const sent = reply(item.question, { selections: { [first.id]: selection([choice.id]) } });
    return { method: "chat.permission", params: replyParams(sent) };
  }
  return {
    method: "chat.permission",
    params: { sessionId: item.sessionId, permissionId: item.permissionId, optionId: choice.id },
  };
}

/// An answer to an ask of a chat this pane does not show: a tool permission's allow or deny once,
/// or a question's choice as its card sends it, the host answers on this click (`chat.asks.answer`,
/// AgentPaneAskAnswer: a chat on this Mac's acpmux only), else that chat opens, where its card
/// takes the answer ("opened"). Another computer's chat always opens. Needs you's rows, Waiting on
/// you (queue/QueueScreen.tsx) and the composer hat answer through this one path.
export async function answerAnotherChat(
  callNative: CallNative,
  item: NeedsYouItem,
  choice: NeedsYouAnswer,
  { peer, open }: { peer: boolean; open: () => unknown },
): Promise<"answered" | "opened"> {
  if (!answerParams(item, choice)) throw new Error("unanswerable");
  if (!peer) return answerFromHome(callNative, item, choice, () => void open());
  await open();
  return "opened";
}

export function useNeedsYou({
  snapshot,
  callNative,
  sideSession,
}: {
  snapshot: Pick<AcpmuxSnapshot, "sessions" | "asks" | "sessionId" | "rows"> &
    Partial<Pick<AcpmuxSnapshot, "queue" | "queueApproval">>;
  callNative: CallNative;
  /// Opens a side session about chat `sessionId` with `question` (direct.ts `btw`, then the host's
  /// `chat.sideChat`); rejects when acpmux or the relay refused it.
  sideSession: (sessionId: string, question: string) => Promise<unknown>;
}): {
  mode: NeedsYouMode;
  items: NeedsYouItem[];
  actions: NeedsYouActions;
  attentionTabs: readonly AttentionTab[];
  pill?: TranscriptNeedsYou;
} {
  const mode = needsYouMode();
  const pillOn = needsYouPillOn();
  const { sessions, asks, sessionId, rows, queue, queueApproval } = snapshot;
  const tabs = useAttentionTabs();
  const items = useMemo(() => {
    if (mode === "off" && !pillOn) return EMPTY_NEEDS_YOU_ITEMS;
    const open: { sessionId?: string; rows: typeof rows; queue: typeof queue; queueApproval: typeof queueApproval } = {
      rows,
      queue,
      queueApproval,
    };
    if (sessionId) open.sessionId = sessionId;
    return needsYouItems({
      sessions,
      asks: asks ?? EMPTY_ASKS,
      open,
      tabs,
    });
  }, [mode, pillOn, sessions, asks, sessionId, rows, queue, queueApproval, tabs]);
  /// Another chat's ask: the app shows that chat's tab or opens it in this chat's side pane on the
  /// right (`chat.asks.open`, AgentPaneAskOpen). Never `chat.select`, which replaced the chat on
  /// screen in its own tab (Leo 2026-10-21). A host that opens none leaves this chat as it is.
  /// `place` other than the right (the default, sent as no `where` so an older host reads it the
  /// same) is the expanded row's pick: the workspace whose tab shows the chat, or a new workspace.
  const isPeer = (item: NeedsYouItem) => Boolean(findSession(sessions, item.sessionId)?.peer);
  /// `there` is what the pane that shows the chat does once it does (Leo 2026-10-20: "have an
  /// option to go to the source, or like have an option to maybe even make a side chat to just ask
  /// like, okay, but what is going on here?"): `turnId` scrolls to the asking turn, `ask` starts
  /// that chat's Ask about this side chat with the question. This pane cannot do either for another
  /// chat (the relay scopes both to the chat a pane shows); the host hands them to that chat's pane
  /// (AgentPaneAskOpen), which answers `{asked: true}` once it took the question.
  const openElsewhere = (
    item: NeedsYouItem,
    place: NeedsYouPlace = "right",
    there: { turnId?: string; ask?: string } = EMPTY_THERE,
  ): Promise<{ asked?: boolean } | undefined> => {
    // Peer sessions stay in the header list; they are not local chats that this pane can open.
    if (isPeer(item)) return Promise.resolve(undefined);
    const params: Record<string, unknown> = { sessionId: item.sessionId };
    if (place !== "right") params.where = place;
    if (there.turnId) params.turnId = there.turnId;
    if (there.ask) params.ask = there.ask;
    return callNative<{ asked?: boolean } | undefined>("chat.asks.open", params).catch(SWALLOW);
  };
  const goTo = (item: NeedsYouItem) => {
    // A tab an agent marked: the app shows it as Search Tabs does.
    if (item.kind === "tab") {
      if (item.tabId) void callNative(ATTENTION_OPEN_OP, { tabId: item.tabId }).catch(SWALLOW);
      return;
    }
    const reveal = () => {
      if (item.turnId) void revealTurnWhenShown(item.turnId);
      else if (item.promptId) {
        if (isPageHidden(document)) return;
        // The held card itself, focused, so Return approves it once the owner has read it.
        const cards = document.querySelectorAll<HTMLElement>(".cv-held[data-held]");
        let card: HTMLElement | undefined;
        for (let i = 0; i < cards.length; i += 1) {
          const each = cards[i]!;
          if (each.getAttribute("data-queued-message") === item.promptId) {
            card = each;
            break;
          }
        }
        card?.scrollIntoView({ block: "center" });
        focusRoute(card, "system", "a Needs You card revealed", { preventScroll: true });
      } else if (!isPageHidden(document)) {
        document
          .querySelector(item.kind === "held" ? ".cv-agent-pair" : ".acpmux-permission")
          ?.scrollIntoView({ block: "nearest" });
      }
    };
    if (item.sessionId === sessionId) return reveal();
    // Another chat's ask: that chat's pane scrolls to the asking turn once it shows.
    void openElsewhere(item, "right", item.turnId ? { turnId: item.turnId } : EMPTY_THERE);
  };
  const actions: NeedsYouActions = {
    answer: async (item, choice) => {
      // `reply` throws on an answer its question cannot take: a refusal, never a stuck row.
      const call = answerParams(item, choice);
      if (!call) throw new Error("unanswerable");
      // The pane may answer only a chat it shows (the relay's session scope and answers rule).
      // Another chat's tool permission is answered by the host on this click, as the home's inbox
      // answers it (`chat.asks.answer`, AgentPaneAskAnswer: allow once or deny once, a chat on this
      // Mac's acpmux only); a host that can't opens that chat, whose card answers it, and the row
      // stays. A question, or another computer's chat, opens the chat on the side.
      if (item.sessionId !== sessionId && item.kind !== "held") {
        const outcome = await answerAnotherChat(callNative, item, choice, {
          peer: isPeer(item),
          open: () => openElsewhere(item),
        });
        if (outcome === "answered") return;
        throw new Error();
      }
      return callNative(call.method, call.params);
    },
    reply: async (item: NeedsYouItem, sent: QuestionReply) => {
      // An expanded question's whole answer goes the way its card sends it: this chat's through the
      // relay; another chat's on this Mac through the host on this click (`replyElsewhere`), else
      // (another computer's, or a host that can't) that chat opens on the side, where its card
      // takes the answer, and the row stays.
      if (item.sessionId !== sessionId) {
        const outcome = isPeer(item)
          ? (await openElsewhere(item), "opened")
          : await replyElsewhere(callNative, sent, () => void openElsewhere(item));
        if (outcome === "answered") return;
        throw new Error();
      }
      return callNative("chat.permission", replyParams(sent));
    },
    context: (item: NeedsYouItem) => askContext(item, sessionId ? { sessionId, rows } : { rows }, sessions),
    open: (item: NeedsYouItem, place: NeedsYouPlace) => void openElsewhere(item, place),
    opensElsewhere: (item: NeedsYouItem) => item.kind !== "tab" && item.sessionId !== sessionId && !isPeer(item),
    goTo,
    ask: async (item, question) => {
      // `_acpmux/btw` is session scoped like an answer: another chat's ask opens in that chat's
      // tab, at the asking turn, and that chat's pane starts the side chat with the question. A
      // host that takes no question (an older app, another computer's chat) only opens the chat,
      // and the row says so. A marked tab names no chat.
      if (item.kind === "tab") throw new Error();
      if (item.sessionId !== sessionId) {
        const there: { turnId?: string; ask?: string } = { ask: question };
        if (item.turnId) there.turnId = item.turnId;
        const opened = await openElsewhere(item, "right", there);
        if (opened?.asked === true) return;
        throw new Error();
      }
      return sideSession(item.sessionId, question);
    },
  };
  // The last ask the pill went to, so the next press goes to the one after it.
  const last = useRef<string | undefined>(undefined);
  // The pill speaks for this chat and the chats it started only (JumpPill.tsx `pillAsks`); the
  // header's list keeps every ask. Peer and missing sessions remain header-only.
  const ours = useMemo(() => {
    if (!pillOn) return EMPTY_NEEDS_YOU_ITEMS;
    const asksForPill = pillAsks(items, sessions, sessionId);
    if (asksForPill.length === 0) return EMPTY_NEEDS_YOU_ITEMS;
    const filtered: NeedsYouItem[] = [];
    for (let i = 0; i < asksForPill.length; i += 1) {
      const item = asksForPill[i]!;
      const target = findSession(sessions, item.sessionId);
      if (target?.peer) continue;
      if (item.sessionId === sessionId || target !== undefined) filtered.push(item);
    }
    return filtered.length > 0 ? filtered : EMPTY_NEEDS_YOU_ITEMS;
  }, [pillOn, items, sessions, sessionId]);
  let elsewhere = 0;
  for (let i = 0; i < ours.length; i += 1) {
    if (ours[i]!.sessionId !== sessionId) elsewhere += 1;
  }
  const pill: TranscriptNeedsYou | undefined =
    pillOn && ours.length > 0
      ? {
          count: ours.length,
          elsewhere,
          next: (behind) => {
            const item = nextAsk(ours, sessionId, behind, last.current);
            if (!item) return;
            last.current = item.id;
            goTo(item);
          },
        }
      : undefined;
  return { mode, items, actions, attentionTabs: tabs, pill };
}
