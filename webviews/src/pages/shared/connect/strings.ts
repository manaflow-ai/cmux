// The connect card's words (Localizable.xcstrings beside it, generated/strings.json by
// scripts/pages/gen-strings.mjs `connect`). Settings reads the same catalog through its own table.
import { useEffect, useState } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { createStrings, type Strings } from "../i18n";
import table from "./generated/strings.json";

export function connectStrings(languages?: readonly string[]): Strings {
  return createStrings(table, languages);
}

/** The card's strings, again after each app language change. */
export function useConnectStrings(): Strings {
  const [strings, setStrings] = useState(() => connectStrings());
  useEffect(() => {
    const view = globalThis.window;
    if (!view) return;
    const doc = view.document;
    const follow = () =>
      setStrings((prev) => {
        const next = connectStrings();
        return next.language === prev.language ? prev : next;
      });
    let attached = false;
    const attach = () => {
      if (attached) return;
      attached = true;
      view.addEventListener("languagechange", follow);
    };
    const detach = () => {
      if (!attached) return;
      attached = false;
      view.removeEventListener("languagechange", follow);
    };
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) detach();
      else {
        attach();
        follow();
      }
    }, doc);
    if (!isPageHidden(doc)) attach();
    return () => {
      stopVisibility();
      detach();
    };
  }, []);
  return strings;
}
