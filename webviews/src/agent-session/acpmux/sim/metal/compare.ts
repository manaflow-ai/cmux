// The words both halves of the Metal transcript's differential check are compared in (sim/metal/README.md): each
// row either side draws becomes entries (a prompt, a reply's text, one tool call, a fold's label and whether it is
// open, a footer, an error card), and two lists of entries are aligned to name what differs.

/** One thing a transcript draws. `id` names its row for a failure's message; it is never compared. */
export type Entry = { k: string; text: string; open?: boolean; failed?: boolean; lead?: boolean; id?: string };

/** A label's numbers as "#": the two halves time a turn from their own clocks. */
export const digitsOut = (text: string) => text.replace(/\d+/g, "#");

/** Text as compared: no spaces, line breaks, ASCII punctuation or controls (markdown's marks and the layout's breaks
 *  differ by design), Unicode normalized. Letters, digits, emoji and replacement characters stay. */
export const norm = (text: string) =>
  text.normalize("NFC").replace(/[\s\u0000-\u001f\u007f!-/:-@[-`{-~\u2026\u00a0\u200b]/g, "");

const key = (entry: Entry) =>
  `${entry.k}|${norm(entry.text)}|${entry.open ? 1 : 0}|${entry.failed ? 1 : 0}|${entry.lead ? 1 : 0}`;

/** The marks the Swift side sends in its hello (MacAgentPaneMarks). */
export type Marks = Record<"open" | "hidden" | "card" | "field" | "wrapped" | "date" | "message" | "unprompted", string>;

/** One Metal item as the Swift side reports it (AgentPaneMetalDiffTests `items`). */
export type MetalItem = {
  id: string; role: number; kind: number; title: string; status: number; text: string;
  image: [number, number]; drawn: string; ink: boolean; blocks: number;
};

const KIND = ["text", "thought", "tool", "diff", "image"] as const;

/** A Metal item's entries: nothing for a row inside a closed fold or one that draws nothing. */
export function metalEntries(item: MetalItem, marks: Marks): Entry[] {
  const { id } = item;
  if (item.title === marks.hidden) return [];
  const open = item.title.endsWith(marks.open);
  let title = open ? item.title.slice(0, -marks.open.length) : item.title;
  if (title.startsWith(marks.unprompted)) title = title.slice(marks.unprompted.length);
  const kind = KIND[item.kind] ?? `kind-${item.kind}`;
  if (title.startsWith(marks.card)) {
    const fields = title.slice(marks.card.length).split(marks.field);
    const what = fields[0] ?? "";
    if (what === "end" || what === "received-details") return [];
    if (what.startsWith("footer")) return [{ k: "footer", text: "", id }];
    if (what === "received") return [{ k: "received", text: `${fields[1] ?? ""} ${fields[2] ?? ""}`, id }];
    if (id.startsWith("failure-")) return [{ k: "failure", text: firstSentence(item.drawn), id }];
    return item.ink ? [{ k: `card:${what}`, text: item.drawn, id }] : [];
  }
  if (!item.ink) return [];
  const plain = title.endsWith(marks.field) ? title.slice(0, -marks.field.length) : title;
  if (/^(Worked for|Failed after|Stopped after) /.test(plain)) return [{ k: "fold", text: digitsOut(plain), open, id }];
  if (item.role === 0) {
    if (kind === "image") return [{ k: "image", text: "", id }];
    // What the bubble draws (its markdown rendered), without the timestamp line a dated prompt draws over it.
    const date = title.startsWith(marks.date) ? title.slice(marks.date.length) : "";
    const drawn = date && item.drawn.startsWith(date) ? item.drawn.slice(date.length) : item.drawn;
    return [{ k: "prompt", text: drawn || item.text, id }];
  }
  if (kind === "text") {
    if (title.startsWith(marks.message)) return [{ k: "received-body", text: item.drawn, id }];
    return [{ k: "reply", text: item.drawn, lead: /^[ \t\u00a0]/.test(item.drawn), id }];
  }
  if (kind === "thought") return [{ k: "thought", text: item.text, id }];
  if (kind === "image") return [{ k: "picture", text: "", id }];
  if (kind === "tool" || kind === "diff") {
    // A shell call draws its words ("Ran tests with cargo") when it has them, else its command.
    const parts = plain.split(marks.field);
    const shell = /^Run `([\s\S]*?)`?$/.exec(parts[0] ?? "");
    const words = shell ? (parts[1] || shell[1] || "") : parts[0] ?? "";
    return [{ k: "tool", text: words.split("\n")[0] ?? "", failed: item.status === 3, open, id }];
  }
  return [{ k: kind, text: item.drawn, id }];
}

const firstSentence = (text: string) => text.split("\n")[0] ?? "";

/** What differs between React's entries and Metal's at one step: each difference with its class. */
export type Difference = { at: number; cls: string; react?: Entry; metal?: Entry };

/** React's and Metal's entries aligned (longest common subsequence on what is compared), the leftovers paired by
 *  kind where they sit between the same matches: a pair is a text, open or failed difference, a leftover a missing
 *  or extra row, and an entry missing at one place and extra at another an order difference. */
export function compare(react: readonly Entry[], metal: readonly Entry[]): Difference[] {
  const a = react.map(key), b = metal.map(key);
  const n = a.length, m = b.length;
  const table = Array.from({ length: n + 1 }, () => new Uint16Array(m + 1));
  for (let i = n - 1; i >= 0; i -= 1)
    for (let j = m - 1; j >= 0; j -= 1)
      table[i]![j] = a[i] === b[j] ? table[i + 1]![j + 1]! + 1 : Math.max(table[i + 1]![j]!, table[i]![j + 1]!);
  const out: Difference[] = [];
  let i = 0, j = 0;
  let gapA: number[] = [], gapB: number[] = [];
  const flush = () => {
    const usedB = new Set<number>();
    for (const x of gapA) {
      const y = gapB.find((index) => !usedB.has(index) && metal[index]!.k === react[x]!.k);
      if (y === undefined) continue;
      usedB.add(y);
      const left = react[x]!, right = metal[y]!;
      const cls = norm(left.text) !== norm(right.text) ? "text"
        : !!left.open !== !!right.open ? "open"
          : !!left.failed !== !!right.failed ? "failed" : "leading-space";
      out.push({ at: x, cls: `${cls} ${left.k}`, react: left, metal: right });
      gapA = gapA.map((index) => (index === x ? -1 : index));
    }
    for (const x of gapA) if (x >= 0) out.push({ at: x, cls: `missing ${react[x]!.k}`, react: react[x] });
    for (const y of gapB) if (!usedB.has(y)) out.push({ at: i, cls: `extra ${metal[y]!.k}`, metal: metal[y] });
    gapA = [];
    gapB = [];
  };
  while (i < n || j < m) {
    if (i < n && j < m && a[i] === b[j]) {
      flush();
      i += 1;
      j += 1;
    } else if (j >= m || (i < n && table[i + 1]![j]! >= table[i]![j + 1]!)) gapA.push(i++);
    else gapB.push(j++);
  }
  flush();
  // The same row missing at one place and extra at another is drawn out of order.
  const extras = new Map(out.filter((d) => d.metal && !d.react).map((d) => [key(d.metal!), d]));
  for (const d of out) {
    if (!d.react || d.metal) continue;
    const other = extras.get(key(d.react));
    if (!other) continue;
    d.cls = `order ${d.react.k}`;
    d.metal = other.metal;
    other.cls = "";
  }
  return out.filter((d) => d.cls).sort((x, y) => x.at - y.at);
}

/** An entry as a failure's message shows it. */
export const show = (entry: Entry | undefined) => {
  if (!entry) return "(nothing)";
  const flags = `${entry.open ? " open" : ""}${entry.failed ? " failed" : ""}${entry.lead ? " leading-space" : ""}`;
  const text = entry.text.length > 90 ? `${entry.text.slice(0, 90)}…` : entry.text;
  return `${entry.k}${flags} ${JSON.stringify(text)} [${entry.id ?? ""}]`;
};
