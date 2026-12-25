// A pull request's body and its comments. When the host sent GitHub's own rendering (`bodyHTML`),
// githubHTML.tsx draws that from its allowlist. Otherwise, or where it cannot parse, this renders
// the Markdown (GitHub flavored: tables, task lists, strikethrough). Like the diff viewer's Rich
// preview (MarkdownPreview.tsx), it draws Markdown as React elements and never sets HTML, so
// nothing in a body can run or restyle the page: raw HTML shows as its text (an HTML comment, a
// pull request template's hint, shows nothing), an image shows its alt text as a link to it, and
// a link opens through the host only when it is https, on the person's click.
import type { Token, Tokens } from "marked";
import { createElement, Fragment, type ReactElement, type ReactNode } from "react";
import { bodyTokens, cachedDrawing, cachedMarkdownDrawing } from "./bodyCache";
import { ALIGN_STYLE, TASK_CHECK_DONE, TASK_CHECK_OPEN, tryFastMarkdown } from "./fastMarkdown";
import { githubHTML } from "./githubHTML";
import { Link, type Open } from "./githubLink";

export { openableLink } from "./githubLink";

const HTML_COMMENT = /^\s*<!--[\s\S]*?-->\s*$/;
const WRAP_PROPS = { className: "gh-md" } as const;

function inline(tokens: readonly Token[] | undefined, open: Open): ReactNode {
  if (!tokens || tokens.length === 0) return null;
  if (tokens.length === 1) return inlineToken(tokens[0]!, open, undefined);
  const out: ReactNode[] = [];
  for (let index = 0; index < tokens.length; index += 1) {
    const node = inlineToken(tokens[index]!, open, index);
    if (node !== null) out.push(node);
  }
  return out.length === 1 ? out[0] : out;
}

function inlineToken(token: Token, open: Open, key: number | undefined): ReactNode {
  switch (token.type) {
    case "strong":
      return <strong key={key}>{inline((token as Tokens.Strong).tokens, open)}</strong>;
    case "em":
      return <em key={key}>{inline((token as Tokens.Em).tokens, open)}</em>;
    case "del":
      return <del key={key}>{inline((token as Tokens.Del).tokens, open)}</del>;
    case "codespan":
      return <code key={key}>{(token as Tokens.Codespan).text}</code>;
    case "br":
      return <br key={key} />;
    case "link": {
      const link = token as Tokens.Link;
      return (
        <Link key={key} href={link.href} open={open}>
          {inline(link.tokens, open)}
        </Link>
      );
    }
    case "image": {
      const image = token as Tokens.Image;
      return (
        <Link key={key} href={image.href} open={open}>
          {image.text || image.href}
        </Link>
      );
    }
    case "text": {
      const text = token as Tokens.Text;
      if (!text.tokens) return text.text;
      const children = inline(text.tokens, open);
      return key === undefined ? children : <Fragment key={key}>{children}</Fragment>;
    }
    case "escape":
      return (token as Tokens.Escape).text;
    case "html": {
      const html = (token as Tokens.HTML).text;
      return HTML_COMMENT.test(html) ? null : html;
    }
    default:
      return "raw" in token ? String(token.raw) : null;
  }
}

function block(token: Token, index: number, open: Open): ReactNode {
  switch (token.type) {
    case "space":
      return null;
    case "heading": {
      const heading = token as Tokens.Heading;
      // A body's headings sit under the page's own: h3 and below.
      const Tag = `h${Math.min(6, Math.max(3, heading.depth + 2))}` as "h3";
      return <Tag key={index}>{inline(heading.tokens, open)}</Tag>;
    }
    case "paragraph":
      return <p key={index}>{inline((token as Tokens.Paragraph).tokens, open)}</p>;
    case "text": {
      const text = token as Tokens.Text;
      return <p key={index}>{text.tokens ? inline(text.tokens, open) : text.text}</p>;
    }
    case "blockquote":
      return <blockquote key={index}>{blocks((token as Tokens.Blockquote).tokens, open)}</blockquote>;
    case "code":
      return (
        <pre key={index}>
          <code>{(token as Tokens.Code).text}</code>
        </pre>
      );
    case "hr":
      return <hr key={index} />;
    case "list": {
      const list = token as Tokens.List;
      const items = list.items.map((item, at) => {
        const children: ReactNode[] = [];
        let childIndex = 0;
        for (let i = 0; i < item.tokens.length; i += 1) {
          const child = item.tokens[i]!;
          if (child.type === "checkbox") continue;
          children.push(block(child, childIndex++, open));
        }
        return (
          <li key={at} data-task={item.task ? (item.checked ? "done" : "open") : undefined}>
            {item.task ? (item.checked ? TASK_CHECK_DONE : TASK_CHECK_OPEN) : null}
            {children}
          </li>
        );
      });
      return list.ordered ? (
        <ol key={index} start={typeof list.start === "number" ? list.start : undefined}>
          {items}
        </ol>
      ) : (
        <ul key={index}>{items}</ul>
      );
    }
    case "table": {
      const table = token as Tokens.Table;
      return (
        <div key={index} className="gh-md-table">
          <table>
            <thead>
              <tr>
                {table.header.map((cell, at) => {
                  const align = table.align[at];
                  return (
                    <th key={at} style={align ? ALIGN_STYLE[align] : undefined}>
                      {inline(cell.tokens, open)}
                    </th>
                  );
                })}
              </tr>
            </thead>
            <tbody>
              {table.rows.map((row, rowAt) => (
                <tr key={rowAt}>
                  {row.map((cell, at) => {
                    const align = table.align[at];
                    return (
                      <td key={at} style={align ? ALIGN_STYLE[align] : undefined}>
                        {inline(cell.tokens, open)}
                      </td>
                    );
                  })}
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      );
    }
    case "html": {
      const html = (token as Tokens.HTML).text;
      return HTML_COMMENT.test(html) ? null : (
        <p key={index} className="gh-md-html">
          {html}
        </p>
      );
    }
    default:
      return "raw" in token ? <p key={index}>{String(token.raw)}</p> : null;
  }
}

/** Fallback renderer over marked's GFM token tree (exported for differential tests). */
export function renderMarkedTokens(tokens: readonly Token[], open: Open): ReactNode {
  return blocks(tokens, open);
}

function blocks(tokens: readonly Token[], open: Open): ReactNode {
  const out: ReactNode[] = [];
  for (let index = 0; index < tokens.length; index += 1) {
    out.push(block(tokens[index]!, index, open));
  }
  return out;
}

function drawMarkdown(source: string, open: Open): ReactElement {
  const content = tryFastMarkdown(source, open) ?? blocks(bodyTokens(source), open);
  return createElement("div", WRAP_PROPS, content);
}

/** GitHub's own rendering of the body when the host sent it (githubHTML.tsx), else `source`
 * rendered here; links open through `open`. */
export function GitHubMarkdown({ source, html, open }: { source: string; html?: string; open: Open }) {
  if (html) {
    const drawn = cachedDrawing(html, open, githubHTML);
    if (drawn) return createElement("div", WRAP_PROPS, drawn);
  }
  return cachedMarkdownDrawing(source, open, drawMarkdown);
}
