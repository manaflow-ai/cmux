// The Files page's strings for every component under FilesPage: the page hands its table down once
// (FilesStringsContext) instead of threading `strings` through each row. Without a provider (a test
// or gallery that renders one component) the English table answers.
import { createContext, useContext } from "react";
import { formatString, type Strings } from "../shared/i18n";
import table from "./generated/strings.json";

const english: Record<string, string> = (table as Record<string, Record<string, string>>).en ?? {};

/** English, for a component drawn without the page's provider. */
export const ENGLISH_FILES_STRINGS: Strings = {
  language: "en",
  t: (key) => english[key] ?? key,
  format: (key, ...args) => formatString(english[key] ?? key, args),
};

export const FilesStringsContext = createContext<Strings>(ENGLISH_FILES_STRINGS);

/** The Files page's strings in the app's language. */
export function useFilesStrings(): Strings {
  return useContext(FilesStringsContext);
}
