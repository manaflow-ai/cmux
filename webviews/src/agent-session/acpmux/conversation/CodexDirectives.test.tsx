// l10n-allow-file: Codex transcript fixtures.
import { expect, test } from "bun:test";
import { renderToStaticMarkup } from "react-dom/server";
import { AcpmuxDirectClient, type EventRecord } from "../direct";
import { renderInline } from "./inlineMarkdown";
import { Markdown } from "./Markdown";

const html = (source: string) => renderToStaticMarkup(<>{renderInline(source)}</>);
const file = ':codex-file-citation{path="llm-rl-source.zip" purpose="output"}';
const done = '::browser-complete{title="Checked <page> & links"}';

test("Codex citations use the same local file chip as Markdown", () => {
  const chip = html("[llm-rl-source.zip](llm-rl-source.zip)");
  expect(chip).not.toContain("href=");
  expect(html("See " + file)).toBe("See " + chip);
  expect(html("**" + file + "**")).toBe("<strong>" + chip + "</strong>");
});

test("a browser completion renders its escaped title", () => {
  expect(html(done)).toContain("<output>");
  expect(html(done)).toContain("Checked &lt;page&gt; &amp; links");
  expect(html(done)).not.toContain("browser-complete");
});

const visible = (source: string) => html(source).replace(/<[^>]+>/g, "");

test("code, escaped, malformed and remote directives stay literal", () => {
  expect(visible("`" + done + "`")).toContain("::browser-complete");
  expect(visible("\\" + file)).toContain(":codex-file-citation");
  expect(visible(done.slice(0, -1))).toContain("::browser-complete");
  for (const path of [
    "https://example.org",
    "//remote/file",
    "file://remote/tmp/a",
    "javascript:alert(1)",
    "../file",
  ]) {
    expect(visible(file.replace("llm-rl-source.zip", path))).toContain(":codex-file-citation");
  }
});

test("adjacent chunks render the complete directive on replay", () => {
  const events: EventRecord[] = [done.slice(0, 12), done.slice(12)].map((text, i) => ({
    seq: i + 1,
    at: 1000 + i,
    dir: "in",
    kind: "agent_message_chunk",
    sessionId: "s",
    msg: {
      method: "session/update",
      params: {
        update: { sessionUpdate: "agent_message_chunk", messageId: "m", content: { type: "text", text } },
        _meta: { acpmux: { segment: "seg.1" } },
      },
    },
  }));
  let source = "";
  const client = AcpmuxDirectClient.replay("s", events, (snapshot) => {
    source = snapshot.rows.find((row) => row.text?.startsWith("::browser"))?.text ?? "";
  });
  try {
    client.seekReplay(1);
    expect(html(source)).not.toContain("<output>");
    client.seekReplay(2);
    expect(source).toBe(done);
    expect(html(source)).toContain("<output>");
  } finally {
    client.close();
  }
});

test("a streaming closing brace completes the chip before the fade ends", () => {
  for (const source of [file, done]) {
    const fresh = renderToStaticMarkup(
      <Markdown streaming fresh={[{ id: 1, born: 0, count: 1 }]}>
        {source}
      </Markdown>,
    );
    expect(fresh).toContain(source === file ? 'data-path="llm-rl-source.zip"' : "<output>");
  }
});
