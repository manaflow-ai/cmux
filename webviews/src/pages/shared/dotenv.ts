/** One `KEY=value` pair read from pasted `.env` text. */
export type DotenvPair = { name: string; value: string };

/** Line breaks across Unix, Windows, classic Mac, and macOS rich-text editors (TextEdit Shift+Return `\u2028`, etc.). */
// oxlint-disable-next-line no-control-regex
export const DOTENV_LINE_BREAK = /\r\n|\r|\n|\u2028|\u2029|\u000b|\u000c|\u0085/;

const KEY = /^[A-Za-z_][A-Za-z0-9_.-]*$/;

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
      return quote === '"' || quote === "\u201c"
        ? inner
            .replace(/\\n/g, "\n")
            .replace(/\\r/g, "\r")
            .replace(/\\(["\\])/g, "$1")
        : inner;
    }
  }
  // An unquoted value ends at a ` #` comment.
  const comment = raw.search(/\s#/);
  return (comment >= 0 ? raw.slice(0, comment) : raw).trim();
}

/** The pairs in pasted `.env` text (`KEY=value` lines, `export KEY=value`, quoted values, `#`
 * comments), the way Vercel's Environment Variables page reads a paste into its Key field. Null when
 * the text holds no `KEY=` line, so a plain name pastes as typed. A repeated key keeps its last value. */
export function parseDotenv(text: string): DotenvPair[] | null {
  const pairs = new Map<string, string>();
  for (const line of text.replace(/^\ufeff/, "").split(DOTENV_LINE_BREAK)) {
    const trimmed = line.trim();
    if (!trimmed || trimmed.startsWith("#")) continue;
    const body = trimmed.replace(/^export\s+/, "");
    const equals = body.indexOf("=");
    if (equals <= 0) continue;
    const name = body.slice(0, equals).trim();
    if (!KEY.test(name)) continue;
    pairs.delete(name);
    pairs.set(name, unquote(body.slice(equals + 1).trim()));
  }
  return pairs.size > 0 ? [...pairs].map(([name, value]) => ({ name, value })) : null;
}

/** The variables after `pairs` were pasted into row `index`'s name: a key another row already has
 * takes the pasted value there, the rest fill row `index` and new rows under it, in paste order. */
export function pasteVariables<V extends { name: string }>(
  rows: readonly V[],
  index: number,
  pairs: readonly DotenvPair[],
): (V | DotenvPair)[] {
  const fresh = pairs.filter((pair) => !rows.some((row, at) => at !== index && row.name === pair.name));
  const next: (V | DotenvPair)[] = rows.map((row, at) => {
    const pasted = at === index ? undefined : pairs.find((pair) => pair.name === row.name);
    return pasted ?? row;
  });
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
  const byName = new Map(pairs.map((pair) => [pair.name, pair.value]));
  const target = rows[index];
  const targetBlank = target !== undefined && target.name === "" && target.value === "";
  const targetMatched = target !== undefined && target.name !== "" && byName.has(target.name);
  const replace = target !== undefined && (targetBlank || (replaceAt && !targetMatched));
  const kept = rows.filter((_, at) => !(replace && at === index));
  const next = kept.map((row) => (byName.has(row.name) ? { ...row, value: byName.get(row.name)! } : row));
  const fresh = pairs.filter((pair) => !kept.some((row) => row.name === pair.name)).map(make);
  let at = Math.min(replace ? index : index + 1, next.length);
  if (!replace && targetMatched) {
    while (at < next.length && byName.has(next[at]!.name)) at += 1;
  }
  next.splice(at, 0, ...fresh);
  return next;
}
