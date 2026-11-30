/** One `KEY=value` pair read from pasted `.env` text. */
export type DotenvPair = { name: string; value: string };

const KEY = /^[A-Za-z_][A-Za-z0-9_.-]*$/;

function unquote(raw: string): string {
  const quote = raw[0];
  if ((quote === '"' || quote === "'" || quote === "`") && raw.length >= 2) {
    const end = raw.indexOf(quote, 1);
    if (end > 0) {
      const inner = raw.slice(1, end);
      return quote === '"'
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
  for (const line of text.split(/\r?\n/)) {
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
