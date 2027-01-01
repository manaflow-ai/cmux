import { Fragment, memo, type ReactNode } from "react";

/** The Markdown an agent's reply uses most, as React nodes: agent text never becomes HTML. */
function inline(text: string): ReactNode[] {
  const parts: ReactNode[] = [];
  const pattern = /`([^`\n]+)`|\*\*([^*\n]+)\*\*|\[([^\]\n]+)\]\((https?:\/\/[^\s)]+)\)|(https?:\/\/[^\s<>)\]]+)/g;
  let at = 0;
  for (const match of text.matchAll(pattern)) {
    if (match.index > at) parts.push(text.slice(at, match.index));
    const [whole, code, bold, label, href, bare] = match;
    if (code) parts.push(<code key={match.index}>{code}</code>);
    else if (bold) parts.push(<strong key={match.index}>{bold}</strong>);
    else
      parts.push(
        <a key={match.index} href={href ?? bare} target="_blank" rel="noreferrer noopener">
          {label ?? bare}
        </a>,
      );
    at = match.index + whole.length;
  }
  if (at < text.length) parts.push(text.slice(at));
  return parts;
}

function block(source: string, key: number): ReactNode {
  const heading = /^#{1,6}\s+(.*)$/.exec(source);
  if (heading) return <h4 key={key}>{inline(heading[1])}</h4>;
  const lines = source.split("\n");
  const list = lines.every((line) => /^\s*([-*]|\d+\.)\s+/.test(line) || /^\s{2,}\S/.test(line));
  if (list) {
    const Tag = /^\s*\d+\./.test(lines[0]) ? "ol" : "ul";
    return (
      <Tag key={key}>
        {lines.map((line, index) => (
          // oxlint-disable-next-line react/no-array-index-key -- lines of one text never reorder
          <li key={index}>{inline(line.replace(/^\s*([-*]|\d+\.)\s+/, ""))}</li>
        ))}
      </Tag>
    );
  }
  return (
    <p key={key}>
      {lines.map((line, index) => (
        // oxlint-disable-next-line react/no-array-index-key -- lines of one text never reorder
        <Fragment key={index}>
          {index > 0 && <br />}
          {inline(line)}
        </Fragment>
      ))}
    </p>
  );
}

export const Markdown = memo(function Markdown({ text }: { text: string }) {
  const nodes: ReactNode[] = [];
  text.split(/^```[^\n]*\n?/m).forEach((part, index) => {
    if (index % 2) {
      nodes.push(
        <pre key={`code-${index}`}>
          <code>{part.replace(/\n$/, "")}</code>
        </pre>,
      );
      return;
    }
    part
      .split(/\n{2,}|(?=^#{1,6}\s)/m)
      .map((piece) => piece.replace(/^\n+|\n+$/g, ""))
      .filter(Boolean)
      .forEach((piece, place) => nodes.push(<Fragment key={`${index}-${place}`}>{block(piece, place)}</Fragment>));
  });
  return <div className="markdown">{nodes}</div>;
});
