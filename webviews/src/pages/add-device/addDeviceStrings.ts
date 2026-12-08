// The Add a Device sheet's strings. main.tsx hands the page its table in the app's language; a test or
// gallery that renders the page without one gets English.
import { formatString, type Strings } from "../shared/i18n";
import table from "./generated/strings.json";

const english: Record<string, string> = (table as Record<string, Record<string, string>>).en ?? {};

/** English, for the page drawn without a table. */
export const ENGLISH_ADD_DEVICE_STRINGS: Strings = {
  language: "en",
  t: (key) => english[key] ?? key,
  format: (key, ...args) => formatString(english[key] ?? key, args),
};
