import { memo, type ReactNode, useState } from "react";

// A small Markdown renderer made for streaming: the text is cut into blocks, each block is a
// memoized component keyed by its position, and a delta only changes the last block's source,
// so one block re-renders per token. An unclosed code fence renders as code while it streams.
// No HTML passes through: everything becomes React text nodes, and links keep only safe schemes.

export type Block =
  | { t: "p"; src: string }
  | { t: "h"; src: string; level: number }
  | { t: "code"; src: string; lang: string; text: string }
  | { t: "quote"; src: string; inner: string }
  | { t: "list"; src: string; ordered: boolean; start: number; items: { raw: string; checked?: boolean }[] }
  | { t: "table"; src: string; head: string[]; align: ("left" | "right" | "center" | undefined)[]; rows: string[][] }
  | { t: "hr"; src: string };

const FENCE = /^ {0,3}(`{3,}|~{3,})\s*([\w+#.-]*)/;
const HEADING = /^ {0,3}(#{1,6})\s+(.*?)\s*#*\s*$/;
const HR = /^ {0,3}([-*_])(?:\s*\1){2,}\s*$/;
const LIST = /^(\s*)([-*+]|\d{1,9}[.)])\s+(.*)$/;
const TABLE_SEP = /^\s*\|?\s*:?-{1,}:?\s*(\|\s*:?-{1,}:?\s*)*\|?\s*$/;

const cells = (line: string) =>
  line
    .trim()
    .replace(/^\||\|$/g, "")
    .split(/(?<!\\)\|/)
    .map((c) => c.trim().replace(/\\\|/g, "|"));

export function parseBlocks(src: string): Block[] {
  const lines = src.replace(/\r\n?/g, "\n").split("\n");
  const out: Block[] = [];
  let i = 0;
  const startsBlock = (l: string) => FENCE.test(l) || HEADING.test(l) || HR.test(l) || /^ {0,3}>/.test(l) || LIST.test(l);
  while (i < lines.length) {
    const line = lines[i]!;
    if (!line.trim()) {
      i++;
      continue;
    }
    const from = i;
    const fence = FENCE.exec(line);
    if (fence) {
      const mark = fence[1]!;
      const body: string[] = [];
      i++;
      while (i < lines.length && !new RegExp(`^ {0,3}${mark[0]}{${mark.length},}\\s*$`).test(lines[i]!)) body.push(lines[i++]!);
      i++; // the closing fence, or past the end while the block is still streaming
      out.push({ t: "code", src: lines.slice(from, i).join("\n"), lang: fence[2] ?? "", text: body.join("\n") });
      continue;
    }
    const h = HEADING.exec(line);
    if (h) {
      i++;
      out.push({ t: "h", src: h[2]!, level: h[1]!.length });
      continue;
    }
    if (HR.test(line)) {
      i++;
      out.push({ t: "hr", src: line });
      continue;
    }
    if (/^ {0,3}>/.test(line)) {
      const body: string[] = [];
      while (i < lines.length && /^ {0,3}>/.test(lines[i]!)) body.push(lines[i++]!.replace(/^ {0,3}> ?/, ""));
      out.push({ t: "quote", src: lines.slice(from, i).join("\n"), inner: body.join("\n") });
      continue;
    }
    const li = LIST.exec(line);
    if (li) {
      const base = li[1]!.length;
      const ordered = /\d/.test(li[2]!);
      const items: { raw: string; checked?: boolean }[] = [];
      let cur: string[] | null = null;
      const push = () => {
        if (!cur) return;
        let raw = cur.join("\n");
        const task = /^\[([ xX])\]\s+/.exec(raw);
        if (task) raw = raw.slice(task[0].length);
        items.push({ raw, checked: task ? task[1] !== " " : undefined });
      };
      while (i < lines.length) {
        const l = lines[i]!;
        const m = LIST.exec(l);
        if (m && m[1]!.length <= base + 1 && /\d/.test(m[2]!) === ordered) {
          push();
          cur = [m[3]!];
        } else if (!l.trim()) {
          // A blank line stays in the item only when indented text follows it.
          const next = lines[i + 1];
          if (next === undefined || !/^\s{2,}\S/.test(next)) break;
          cur!.push("");
        } else if (/^\s{2,}/.test(l) || (!startsBlock(l) && cur)) {
          cur!.push(l.replace(/^\s+/, (s) => s.slice(Math.min(s.length, base + 2))));
        } else break;
        i++;
      }
      push();
      out.push({ t: "list", src: lines.slice(from, i).join("\n"), ordered, start: ordered ? Number.parseInt(li[2]!, 10) : 1, items });
      continue;
    }
    if (line.includes("|") && i + 1 < lines.length && TABLE_SEP.test(lines[i + 1]!) && lines[i + 1]!.includes("-")) {
      const head = cells(line);
      const align = cells(lines[i + 1]!).map((c) => (c.startsWith(":") && c.endsWith(":") ? "center" : c.endsWith(":") ? "right" : c.startsWith(":") ? "left" : undefined));
      i += 2;
      const rows: string[][] = [];
      while (i < lines.length && lines[i]!.trim() && lines[i]!.includes("|")) rows.push(cells(lines[i++]!));
      out.push({ t: "table", src: lines.slice(from, i).join("\n"), head, align, rows });
      continue;
    }
    while (i < lines.length && lines[i]!.trim() && (i === from || !startsBlock(lines[i]!))) i++;
    out.push({ t: "p", src: lines.slice(from, i).join("\n") });
  }
  return out;
}

export function safeHref(url: string): string | null {
  const u = url.trim();
  if (/^(https?:|mailto:)/i.test(u)) return u;
  if (/^[/#]/.test(u) && !u.startsWith("//")) return u;
  return null;
}

// One pass, earliest match wins: code spans shield their content from the other rules.
const INLINE = /(`+)([\s\S]*?[^`])\1(?!`)|!?\[([^\]]*)\]\(([^)\s]+)(?:\s+"[^"]*")?\)|(\*\*|__)(?=\S)([\s\S]*?\S)\5|(\*|_)(?=\S)([\s\S]*?\S)\7(?![\w*])|~~(?=\S)([\s\S]*?\S)~~|(https?:\/\/[^\s<>)\]]*[^\s<>)\].,;:!?'"])|\\([\\`*_{}[\]()#+\-.!|~>])/g;

export function inline(src: string, keyBase = ""): ReactNode[] {
  const out: ReactNode[] = [];
  let last = 0;
  let n = 0;
  for (const m of src.matchAll(INLINE)) {
    const at = m.index;
    // `_` inside a word is not emphasis (snake_case names are common in answers).
    if (m[7] === "_" && at > 0 && /\w/.test(src[at - 1]!)) continue;
    if (at > last) out.push(src.slice(last, at));
    const key = `${keyBase}${n++}`;
    if (m[1]) out.push(<code key={key}>{m[2]!.replace(/^ (.*) $/, "$1")}</code>);
    else if (m[4] !== undefined) {
      const href = safeHref(m[4]);
      const label = m[3] ? inline(m[3], `${key}.`) : m[4];
      out.push(
        href ? (
          <a key={key} href={href} target="_blank" rel="noreferrer noopener">
            {label}
          </a>
        ) : (
          <span key={key}>{label}</span>
        ),
      );
    } else if (m[5]) out.push(<strong key={key}>{inline(m[6]!, `${key}.`)}</strong>);
    else if (m[7]) out.push(<em key={key}>{inline(m[8]!, `${key}.`)}</em>);
    else if (m[9] !== undefined) out.push(<del key={key}>{inline(m[9], `${key}.`)}</del>);
    else if (m[10])
      out.push(
        <a key={key} href={m[10]} target="_blank" rel="noreferrer noopener">
          {m[10]}
        </a>,
      );
    else if (m[11]) out.push(m[11]);
    last = at + m[0].length;
  }
  if (last < src.length) out.push(src.slice(last));
  return out;
}

function withBreaks(src: string): ReactNode[] {
  const parts = src.split(/(?: {2,}|\\)\n/);
  if (parts.length === 1) return inline(src);
  return parts.flatMap((p, i) => (i ? [<br key={`b${i}`} />, ...inline(p, `${i}:`)] : inline(p, "0:")));
}

export function CodeBlock({ lang, text }: { lang?: string; text: string }) {
  const [copied, setCopied] = useState(false);
  return (
    <div className="md-code">
      <div className="md-code-bar">
        <span>{lang || "text"}</span>
        <button
          type="button"
          className="btn ghost sm"
          onClick={() => {
            void navigator.clipboard?.writeText(text);
            setCopied(true);
            setTimeout(() => setCopied(false), 1200);
          }}
        >
          {copied ? "Copied" : "Copy"}
        </button>
      </div>
      <pre>
        <code>{text}</code>
      </pre>
    </div>
  );
}

const BlockView = memo(function BlockView({ b }: { b: Block }) {
  switch (b.t) {
    case "p":
      return <p>{withBreaks(b.src)}</p>;
    case "h": {
      const Tag = `h${Math.min(b.level + 1, 6)}` as "h2";
      return <Tag>{inline(b.src)}</Tag>;
    }
    case "code":
      return <CodeBlock lang={b.lang} text={b.text} />;
    case "quote":
      return (
        <blockquote>
          <Blocks src={b.inner} />
        </blockquote>
      );
    case "hr":
      return <hr />;
    case "list": {
      const body = b.items.map((it, i) => {
        const blocks = parseBlocks(it.raw);
        const [first, ...rest] = blocks;
        return (
          <li key={i} className={it.checked === undefined ? undefined : "task"}>
            {it.checked !== undefined && <input type="checkbox" checked={it.checked} readOnly disabled />}
            {first?.t === "p" ? withBreaks(first.src) : first && <BlockView b={first} />}
            {rest.map((r, j) => (
              <BlockView key={j} b={r} />
            ))}
          </li>
        );
      });
      return b.ordered ? <ol start={b.start}>{body}</ol> : <ul>{body}</ul>;
    }
    case "table":
      return (
        <div className="md-table">
          <table>
            <thead>
              <tr>
                {b.head.map((c, i) => (
                  <th key={i} style={{ textAlign: b.align[i] }}>
                    {inline(c)}
                  </th>
                ))}
              </tr>
            </thead>
            <tbody>
              {b.rows.map((r, i) => (
                <tr key={i}>
                  {b.head.map((_, j) => (
                    <td key={j} style={{ textAlign: b.align[j] }}>
                      {inline(r[j] ?? "")}
                    </td>
                  ))}
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      );
  }
}, sameBlock);

function sameBlock(a: { b: Block }, b: { b: Block }) {
  return a.b.t === b.b.t && a.b.src === b.b.src && (a.b.t !== "h" || a.b.level === (b.b as typeof a.b).level);
}

function Blocks({ src }: { src: string }) {
  return (
    <>
      {parseBlocks(src).map((b, i) => (
        <BlockView key={i} b={b} />
      ))}
    </>
  );
}

export const Markdown = memo(function Markdown({ text }: { text: string }) {
  return (
    <div className="md">
      <Blocks src={text} />
    </div>
  );
});
