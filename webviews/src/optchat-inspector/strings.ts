// The inspector's words, from ./Localizable.xcstrings through scripts/pages/gen-strings.mjs
// (generated/strings.json, every language bundled: the standalone page optchat-chief serves has no
// locale files beside it). The language is the app's (`appLanguages()`: the Language setting in the
// app's page, else the browser's), and follows each `languagechange`.
import { Fragment, createElement, useSyncExternalStore, type ReactNode } from "react";
import { createStrings, type Strings } from "../pages/shared/i18n";
import table from "./generated/strings.json";

/** The inspector's strings: `t` plain, `f` with `%@`/`%d` arguments (a plural key picks its form by
 *  the first), `r` the same with React nodes (a glossary term) as arguments. */
export type InspectorStrings = {
  readonly language: string;
  t(key: string): string;
  f(key: string, ...args: Array<string | number>): string;
  r(key: string, ...args: ReactNode[]): ReactNode;
};

// A node argument is formatted as a private-use marker, then the text is cut at the markers.
const OPEN = "";
const CLOSE = "";
const MARKER = new RegExp(`${OPEN}(\\d+)${CLOSE}`, "g");

function wrap(strings: Strings): InspectorStrings {
  return {
    language: strings.language,
    t: (key) => strings.t(`inspector.${key}`),
    f: (key, ...args) => strings.format(`inspector.${key}`, ...args.map(String)),
    r: (key, ...args) => {
      const text = strings.format(
        `inspector.${key}`,
        ...args.map((arg, i) =>
          typeof arg === "string" || typeof arg === "number" ? String(arg) : `${OPEN}${i}${CLOSE}`,
        ),
      );
      const parts = text.split(MARKER);
      // split with one capture group: even indexes are text, odd ones an argument's index.
      return parts.map((part, i) =>
        i % 2 === 0 ? part : createElement(Fragment, { key: `arg${i}` }, args[Number(part)]),
      );
    },
  };
}

let current = wrap(createStrings(table));
const listeners = new Set<() => void>();
globalThis.window?.addEventListener("languagechange", () => {
  current = wrap(createStrings(table));
  for (const listener of listeners) listener();
});

function subscribe(listener: () => void): () => void {
  listeners.add(listener);
  return () => listeners.delete(listener);
}

const snapshot = () => current;

/** The inspector's strings in the app's language now; re-renders the caller when it changes. */
export function useStrings(): InspectorStrings {
  return useSyncExternalStore(subscribe, snapshot, snapshot);
}
