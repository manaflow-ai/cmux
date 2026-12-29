import english from "../pages/diff/generated/locales/en.json";
import { createStrings, type Strings, type StringTable } from "../pages/shared/i18n";

export type DiffLocaleLoaders = Record<string, () => Promise<{ default: Record<string, string> }>>;

/** One page's loaded labels. English is eager; translations load only when selected. */
export class DiffLabelCatalog {
  private readonly tables: StringTable;
  private readonly pending = new Map<string, Promise<void>>();
  private readonly loaded = new Set(["en"]);
  private readonly stringsCache = new Map<string, Strings>();

  constructor(private readonly loaders: DiffLocaleLoaders) {
    // Retain the complete locale list for the shared document languagechange handler.
    const tables: StringTable = {};
    for (const locale of Object.keys(loaders)) tables[locale] = {};
    tables.en = english;
    this.tables = tables;
  }

  load(language: string): Promise<void> {
    if (this.loaded.has(language)) return Promise.resolve();
    const loader = this.loaders[language];
    if (!loader) return Promise.reject(new Error(`Unsupported diff locale: ${language}`));
    const existing = this.pending.get(language);
    if (existing) return existing;
    const promise = loader().then(
      ({ default: table }) => {
        this.tables[language] = table;
        this.stringsCache.delete(language);
        this.loaded.add(language);
        this.pending.delete(language);
      },
      (error: unknown) => {
        this.pending.delete(language);
        throw error;
      },
    );
    this.pending.set(language, promise);
    return promise;
  }

  /** A loaded language's table. */
  table(language: string): Record<string, string> {
    if (!this.loaded.has(language)) throw new Error(`Diff locale must load before rendering: ${language}`);
    return this.tables[language] as Record<string, string>;
  }

  strings(language: string): Strings {
    if (!this.loaded.has(language)) throw new Error(`Diff locale must load before rendering: ${language}`);
    let cached = this.stringsCache.get(language);
    if (!cached) {
      cached = createStrings(this.tables, [language]);
      this.stringsCache.set(language, cached);
    }
    return cached;
  }
}
