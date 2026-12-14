// Localized strings for the Cmd+Shift+P Cloud pricing sheet (generated from acpmux Localizable.xcstrings.d
// by scripts/pages/gen-strings.mjs). Adapts the shared page table to CloudPricingCards's Translate signature.
import type { StringValues, Translate } from "../../agent-session/acpmux/i18n";
import { createStrings } from "../shared/i18n";
import raw from "./generated/strings.json";

const table = raw as Record<string, Record<string, string>>;

export function createPricingTranslate(languages?: readonly string[]): Translate {
  const strings = createStrings(table, languages);
  return (key, values?: StringValues) => {
    const text = strings.t(key);
    if (!values) return text;
    return text.replace(/\{(\w+)\}/g, (match, name: string) => (name in values ? String(values[name]) : match));
  };
}
