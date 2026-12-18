// l10n-allow-file: transcript fixtures, not shipped UI.
import { expect, test } from "bun:test";
import { renderToStaticMarkup } from "react-dom/server";
import { Markdown } from "./Markdown";

const widget = (payload: string) => `\uE200genui\uE202${payload}\uE201`;
const marker = widget('{"list_automations":{}}');
const destination = 'href="https://chatgpt.com/scheduled"';
const draw = (source: string) => renderToStaticMarkup(<Markdown>{source}</Markdown>);

test("the task list in a reply is a named link to Scheduled in ChatGPT", () => {
  const html = draw(`Before\n\n${marker}\n\nAfter`);
  expect(html).toContain(destination);
  expect(html).toMatch(/Before[\s\S]*<a\b[^>]*>[\s\S]*(tasks|automations)[\s\S]*<\/a>[\s\S]*After/i);
  expect(html).not.toMatch(/[\uE200-\uE202]|genui|list_automations/);
});

test("each task list renders in place, including JSON with spaces and tabs", () => {
  const spaced = widget('{ "list_automations"\t: { } }');
  const html = draw(`${marker} between ${spaced}`);
  expect(html.split(destination)).toHaveLength(3);
  expect(html.split(destination)[1]).toContain("between");
});

test("code, sent prompts and link labels never acquire a task action", () => {
  for (const source of [`\`${marker}\``, `\`\`\`\n${marker}\n\`\`\``, `[${marker}](https://example.com)`]) {
    expect(draw(source)).not.toContain(destination);
  }
  expect(renderToStaticMarkup(<Markdown tools>{marker}</Markdown>)).not.toContain(destination);
});

test("unrelated, partial and nonempty widget payloads cannot create a task action", () => {
  for (const source of [
    widget('{"other":{}}'),
    marker.slice(0, -1),
    widget('{"list_automations":}'),
    widget('{"list_automations":{"href":"https://example.com"}}'),
  ]) {
    expect(draw(source)).not.toContain(destination);
  }
});

test("a streamed task request appears as one link only when complete", () => {
  const stream = (part: string) => renderToStaticMarkup(<Markdown streaming>{`Tasks ${part}`}</Markdown>);
  for (let end = 1; end < marker.length; end++) {
    const html = stream(marker.slice(0, end));
    expect(html).toContain("Tasks");
    expect(html).not.toMatch(/[\uE200-\uE202]|genui|list_automations|chatgpt\.com/);
  }
  expect(stream(marker)).toContain(destination);
  expect(draw(marker.slice(0, -1)).replaceAll("<wbr/>", "")).toContain("list_automations");
});
