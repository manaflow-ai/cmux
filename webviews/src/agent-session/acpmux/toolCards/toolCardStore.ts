// The chat's tool cards the host pushes (`toolCards`, CmuxNextAgentPane AgentPaneToolCard): cards a
// cmux tool raises in this chat, such as an agent's Move to Cloud ask (cmuxterm-hq#1874 slice 5).
// The host owns each card and its text (already in the user's language); the page draws it and
// sends a click back as `chat.toolCard.respond {id, action}`, which the host takes only with a real
// gesture in the pane. A card may have one text field (`input`, a secret the person types): its value
// goes as `value`, only with a button that `submitsInput`, and is never kept here. A module store, so
// a push that arrives before the chat mounts is kept.
import { viewStore } from "../paneViewStore";

/// `check`: the action is the card's checkmark ("Ask me first"), drawn checked when true; a click
/// sends the action like a button and the host pushes the card again with the new value.
export type ToolCardAction = { id: string; title: string; hint?: string; submitsInput?: boolean; check?: boolean };
export type ToolCardInput = { placeholder: string; secure: boolean; maxBytes: number };
export type ToolCard = {
  id: string;
  state: "ask" | "working" | "done" | "failed";
  text: string;
  actions: ToolCardAction[];
  input?: ToolCardInput;
};

const STATES = new Set<string>(["ask", "working", "done", "failed"]);
// One list a pane view (paneViewStore.ts); the page itself is the null view.
const store = viewStore<ToolCard[]>([]);

function readAction(value: unknown): ToolCardAction | undefined {
  const action = value as Partial<ToolCardAction> | null;
  if (!action || typeof action.id !== "string" || typeof action.title !== "string") return undefined;
  const parsed: ToolCardAction = { id: action.id, title: action.title };
  if (typeof action.hint === "string") parsed.hint = action.hint;
  if (action.submitsInput === true) parsed.submitsInput = true;
  if (typeof action.check === "boolean") parsed.check = action.check;
  return parsed;
}

function readInput(value: unknown): ToolCardInput | undefined {
  const input = value as Partial<ToolCardInput> | null | undefined;
  if (!input || typeof input.placeholder !== "string" || typeof input.secure !== "boolean") return undefined;
  if (typeof input.maxBytes !== "number" || !Number.isInteger(input.maxBytes) || input.maxBytes <= 0) return undefined;
  return { placeholder: input.placeholder, secure: input.secure, maxBytes: input.maxBytes };
}

function sameCard(a: ToolCard, b: ToolCard): boolean {
  return (
    a.id === b.id &&
    a.state === b.state &&
    a.text === b.text &&
    a.input?.placeholder === b.input?.placeholder &&
    a.input?.secure === b.input?.secure &&
    a.input?.maxBytes === b.input?.maxBytes &&
    a.actions.length === b.actions.length &&
    a.actions.every((action, index) => {
      const old = b.actions[index]!;
      return (
        action.id === old.id &&
        action.title === old.title &&
        action.hint === old.hint &&
        action.submitsInput === old.submitsInput &&
        action.check === old.check
      );
    })
  );
}

/// Replaces the cards from a host push; anything malformed is dropped.
export function setToolCards(value: unknown, view: string | null = null): void {
  const cards: ToolCard[] = [];
  if (Array.isArray(value)) {
    for (const item of value) {
      const card = item as Partial<ToolCard> | null;
      if (
        !card ||
        typeof card.id !== "string" ||
        typeof card.text !== "string" ||
        typeof card.state !== "string" ||
        !STATES.has(card.state)
      )
        continue;
      const actions: ToolCardAction[] = [];
      if (Array.isArray(card.actions)) {
        for (const rawAction of card.actions) {
          const parsed = readAction(rawAction);
          if (parsed) actions.push(parsed);
        }
      }
      const input = readInput(card.input);
      const next: ToolCard = {
        id: card.id,
        state: card.state as ToolCard["state"],
        text: card.text,
        actions,
      };
      if (input) next.input = input;
      cards.push(next);
    }
  }
  const previous = store.get(view);
  // Host pushes can repeat the same normalized cards. Keep the snapshot and wake no reader.
  if (cards.length === previous.length && cards.every((card, index) => sameCard(card, previous[index]!))) return;
  store.set(cards, view);
}

/// The cards kept now (the hook's snapshot; tests read it directly).
export function currentToolCards(view: string | null = null): ToolCard[] {
  return store.get(view);
}

export function useToolCards(): ToolCard[] {
  return store.use();
}

declare global {
  interface Window {
    /// The old host's script for the `toolCards` event (CmuxNextAgentPane AgentPaneToolCard).
    cmuxAcpmuxToolCards?: (value: unknown) => void;
  }
}
if (typeof window !== "undefined") window.cmuxAcpmuxToolCards = setToolCards;
