/** One `KEY=value` pair read from pasted `.env` text. */
export type DotenvPair = { name: string; value: string };

/** Line breaks across Unix, Windows, classic Mac, and macOS rich-text editors (TextEdit Shift+Return `\u2028`, etc.). */
// oxlint-disable-next-line no-control-regex
export const DOTENV_LINE_BREAK = /\r\n|\r|\n|\u2028|\u2029|\u000b|\u000c|\u0085/;

const KEY = /^[A-Za-z_][A-Za-z0-9_.-]*$/;
const ESCAPED_NL_RE = /\\n/g;
const ESCAPED_CR_RE = /\\r/g;
const ESCAPED_QUOTE_RE = /\\(["\\])/g;
const INLINE_COMMENT_RE = /\s#/;

const CLOSING_QUOTE: Record<string, string> = {
  '"': '"',
  "'": "'",
  "`": "`",
  "\u201c": "\u201d",
  "\u2018": "\u2019",
};

function unquote(raw: string): string {
  const quote = raw[0];
  const closer = quote ? CLOSING_QUOTE[quote] : undefined;
  if (closer && raw.length >= 2) {
    const end = raw.indexOf(closer, 1);
    if (end > 0) {
      const inner = raw.slice(1, end);
      if ((quote === '"' || quote === "\u201c") && inner.includes("\\")) {
        return inner.replace(ESCAPED_NL_RE, "\n").replace(ESCAPED_CR_RE, "\r").replace(ESCAPED_QUOTE_RE, "$1");
      }
      return inner;
    }
  }
  // An unquoted value ends at a ` #` comment.
  const comment = raw.includes("#") ? raw.search(INLINE_COMMENT_RE) : -1;
  return (comment >= 0 ? raw.slice(0, comment) : raw).trim();
}

/** The pairs in pasted `.env` text (`KEY=value` lines, `export KEY=value`, quoted values, `#`
 * comments), the way Vercel's Environment Variables page reads a paste into its Key field. Null when
 * the text holds no `KEY=` line, so a plain name pastes as typed. A repeated key keeps its last value. */
const EXPORT_PREFIX = /^export\s+/;

export function parseDotenv(text: string): DotenvPair[] | null {
  const clean = text.charCodeAt(0) === 0xfeff ? text.slice(1) : text;
  const lines = clean.split(DOTENV_LINE_BREAK);
  const pairs = new Map<string, string>();
  for (let i = 0; i < lines.length; i += 1) {
    const trimmed = lines[i]!.trim();
    if (!trimmed || trimmed.charCodeAt(0) === 35) continue;
    const body = trimmed.startsWith("export") ? trimmed.replace(EXPORT_PREFIX, "") : trimmed;
    const equals = body.indexOf("=");
    if (equals <= 0) continue;
    const name = body.slice(0, equals).trim();
    if (!KEY.test(name)) continue;
    pairs.delete(name);
    pairs.set(name, unquote(body.slice(equals + 1).trim()));
  }
  if (pairs.size === 0) return null;
  const out: DotenvPair[] = [];
  for (const [name, value] of pairs) out.push({ name, value });
  return out;
}

/** The variables after `pairs` were pasted into row `index`'s name: a key another row already has
 * takes the pasted value there, the rest fill row `index` and new rows under it, in paste order. */
export function pasteVariables<V extends { name: string }>(
  rows: readonly V[],
  index: number,
  pairs: readonly DotenvPair[],
): (V | DotenvPair)[] {
  const otherNames = new Set<string>();
  for (let at = 0; at < rows.length; at += 1) {
    if (at !== index) otherNames.add(rows[at]!.name);
  }
  const firstPair = new Map<string, DotenvPair>();
  const fresh: DotenvPair[] = [];
  for (let i = 0; i < pairs.length; i += 1) {
    const pair = pairs[i]!;
    if (!firstPair.has(pair.name)) firstPair.set(pair.name, pair);
    if (!otherNames.has(pair.name)) fresh.push(pair);
  }
  const next: (V | DotenvPair)[] = [];
  for (let at = 0; at < rows.length; at += 1) {
    const row = rows[at]!;
    next.push(at === index ? row : (firstPair.get(row.name) ?? row));
  }
  next.splice(index, 1, ...fresh);
  return next;
}

/** A name that reads as a credential (`*_API_KEY`, `*_TOKEN`, `*_SECRET`, `*_PASSWORD`, ...): such a value
 * belongs with the secrets, which are write-only, not with plain variables anyone with the environment reads. */
export const KEY_SHAPED = /(^|_)(API_KEY|APIKEY|TOKEN|SECRET|SECRET_KEY|ACCESS_KEY|PRIVATE_KEY|PASSWORD|PASSWD)$/i;

/** The rows after `.env` `pairs` were pasted into row `index`: a key another row already has takes the
 * pasted value in place (keeping that row's id and its other fields), the rest replace row `index` when it is
 * blank or `replaceAt` (a paste into its name, or a multi-line `.env` paste), else go in under it, in paste order.
 * `make` builds a new row. */
export function mergeDotenv<Row extends { name: string; value: string }>(
  rows: readonly Row[],
  index: number,
  pairs: readonly DotenvPair[],
  make: (pair: DotenvPair) => Row,
  replaceAt = false,
): Row[] {
  const byName = new Map<string, string>();
  for (let i = 0; i < pairs.length; i += 1) {
    const pair = pairs[i]!;
    byName.set(pair.name, pair.value);
  }
  const target = rows[index];
  const targetBlank = target !== undefined && target.name === "" && target.value === "";
  const targetMatched = target !== undefined && target.name !== "" && byName.has(target.name);
  const replace = target !== undefined && (targetBlank || (replaceAt && !targetMatched));
  const keptNames = new Set<string>();
  const next: Row[] = [];
  for (let rowAt = 0; rowAt < rows.length; rowAt += 1) {
    if (replace && rowAt === index) continue;
    const row = rows[rowAt]!;
    keptNames.add(row.name);
    const value = byName.get(row.name);
    next.push(value !== undefined ? { ...row, value } : row);
  }
  const fresh: Row[] = [];
  for (let i = 0; i < pairs.length; i += 1) {
    const pair = pairs[i]!;
    if (!keptNames.has(pair.name)) fresh.push(make(pair));
  }
  let at = Math.min(replace ? index : index + 1, next.length);
  if (!replace && targetMatched) {
    while (at < next.length && byName.has(next[at]!.name)) at += 1;
  }
  next.splice(at, 0, ...fresh);
  return next;
}
