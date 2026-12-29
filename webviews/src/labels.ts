// Strings come from pages/diff/Localizable.xcstrings through scripts/pages/gen-strings.mjs.
import english from "./pages/diff/generated/locales/en.json";
import { diffLocaleLoaders } from "./pages/diff/generated/localeLoaders";
import { appLanguages } from "./pages/shared/appLanguage";
import { resolveLanguage } from "./pages/shared/i18n";
import { DiffLabelCatalog } from "./diff/labelCatalog";

const catalog = new DiffLabelCatalog(diffLocaleLoaders);
const availableLanguages = ["en", ...Object.keys(diffLocaleLoaders)];

type CatalogKey = keyof typeof english;
/** Distributes over the catalog's keys: the table also holds the changes view's git strings. */
type ViewerKey<K> = K extends `diffViewer.${infer Key}` ? Key : never;
export type DiffViewerLabelKey = ViewerKey<CatalogKey>;
export type DiffViewerLabelResolver = (key: DiffViewerLabelKey) => string;
export type DiffViewerLanguage = string;

const VIEWER_PREFIX = "diffViewer.";
const VIEWER_PREFIX_LEN = VIEWER_PREFIX.length;

/** The viewer's own keys; the table also carries the changes view's git strings (diff-viewer/git.ts). */
const viewerKeyPairs: ReadonlyArray<readonly [string, DiffViewerLabelKey]> = [];
const englishGitStrings: Record<string, string> = {};
for (const key in english) {
  if (key.startsWith(VIEWER_PREFIX)) {
    const shortKey = key.slice(VIEWER_PREFIX_LEN) as DiffViewerLabelKey;
    (viewerKeyPairs as Array<readonly [string, DiffViewerLabelKey]>).push([key, shortKey]);
  } else {
    englishGitStrings[key] = (english as Record<string, string>)[key]!;
  }
}

function pickGitStrings(table: Record<string, string>): Record<string, string> {
  if (table === english) return { ...englishGitStrings };
  const out: Record<string, string> = {};
  for (const key in table) {
    if (!key.startsWith(VIEWER_PREFIX)) out[key] = table[key]!;
  }
  return out;
}

/** The first supported app locale, using the same resolution as every page. */
export function diffViewerLanguage(languages: readonly string[] = appLanguages()): DiffViewerLanguage {
  return resolveLanguage(languages, availableLanguages);
}

/** Unprefixed labels for protocol callers that still supply an override table. */
export function diffViewerLabelsFor(language: DiffViewerLanguage): Record<DiffViewerLabelKey, string> {
  const strings = catalog.strings(language);
  const out = {} as Record<DiffViewerLabelKey, string>;
  for (let i = 0; i < viewerKeyPairs.length; i += 1) {
    const pair = viewerKeyPairs[i]!;
    out[pair[1]] = strings.t(pair[0]);
  }
  return out;
}

/** The loaded table's changes view strings in `language` and English, for the reused Stage, Commit and Push. */
export function diffGitStrings(language: DiffViewerLanguage): Record<string, Record<string, string>> {
  const table = catalog.table(language);
  if (language === "en") return { en: pickGitStrings(table) };
  return { en: { ...englishGitStrings }, [language]: pickGitStrings(table) };
}
/** Resolves before any diff UI is rendered; a failed locale fetch never paints English first. */
export function loadDiffViewerLabels(language: DiffViewerLanguage = diffViewerLanguage()): Promise<void> {
  return catalog.load(language);
}

type LabelResolverOptions = {
  assertMissing?: boolean;
  /** Overrides the language read from appLanguages() (tests). */
  language?: DiffViewerLanguage;
};

export function shouldAssertMissingLabels(): boolean {
  return Boolean(import.meta.env?.DEV);
}

export function createDiffViewerLabelResolver(
  labels: Record<string, string> | undefined,
  options: LabelResolverOptions = {},
): DiffViewerLabelResolver {
  const strings = catalog.strings(options.language ?? diffViewerLanguage());
  const assertMissing = options.assertMissing === true;
  let missingKeys: Set<DiffViewerLabelKey> | undefined;
  return (key) => {
    // Classic hosts may customize labels; the page host does not need to send any.
    const override = labels?.[key];
    if (typeof override === "string" && override.trim()) return override;
    const catalogKey = `diffViewer.${key}`;
    const value = strings.t(catalogKey);
    if (value === catalogKey && assertMissing) {
      if (missingKeys === undefined) missingKeys = new Set();
      if (!missingKeys.has(key)) {
        missingKeys.add(key);
        throw new Error(`Missing cmux diff viewer label: ${key}`);
      }
    }
    return value;
  };
}
