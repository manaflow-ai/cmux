// The OptChat terms the page explains (hover or focus a dotted word). Each one's explanation is
// the catalog string `inspector.glossary.<term>` (Localizable.xcstrings).
export const TERMS = [
  "turn",
  "view",
  "node",
  "level",
  "zoom",
  "date",
  "settle",
  "fold",
  "compactor",
  "mark",
  "grid",
  "marker",
  "cache",
  "unchanged",
  "unsummarized",
  "exact",
  "layout",
] as const;

export type Term = (typeof TERMS)[number];
