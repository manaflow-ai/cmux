// What a component's Markdown was drawn from, told to a reader of its row: the rows of the app's Metal transcript
// (metalRows/CapturedRow.tsx). Nobody reads it anywhere else.
import { createContext } from "react";
import type { ReferenceScope } from "./bareReferences";
import type { MarkdownOptions } from "./markdownOptions";

/** What a Markdown is drawn with, but for what its own text says. */
export type WordOptions = Omit<MarkdownOptions, "noteIds" | "notePrefix" | "overBudget">;

/** Where words are drawn. */
export type MarkdownPlace = {
  /** The turn a bare `#N` is read in; null outside a transcript. */
  scope: ReferenceScope | null;
  /** In another agent's message, and the other machine it came from: "" when it names none, undefined for this Mac. */
  message?: true;
  host?: string;
};

export type DrawnMarkdown = {
  text: string;
  streaming: boolean;
  messageAt?: number;
  /** Its fences are never coloured. */
  plain?: boolean;
  options: WordOptions;
  place: MarkdownPlace;
};

/** Takes each `Markdown` drawn under it, by its element. */
export type TakeMarkdown = (host: Element, drawn: DrawnMarkdown) => void;

export const MarkdownReads = createContext<TakeMarkdown | undefined>(undefined);
