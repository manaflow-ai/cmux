// The transcript's running rows (compaction, tool groups, MCP calls, a message card, command and
// shell rows) draw `Spinner`: Leo 2026-10-20 ("why do these things not spin?") saw "Compacting the
// conversation…" with a ring that never moved, because no rule animated it. Agent work marks itself
// `data-working` so the working look (WORKING-LOOK, conversation.css) can draw it; the loops
// themselves are checked in a browser (test/static-status-loops.test.ts).
import { expect, test } from "bun:test";
import { renderToStaticMarkup } from "react-dom/server";
import { CompactionNote } from "./CompactionNote";
import { Spinner } from "./icons";

test("a running compaction draws the transcript spinner", () => {
  const html = renderToStaticMarkup(<CompactionNote compaction={{ state: "running" }} />);
  expect(html).toContain('class="cv-spinner"');
  expect(html).toContain("data-working");
});

test("a spinner keeps its own class next to the caller's", () => {
  const html = renderToStaticMarkup(<Spinner className="acpmux-harness-spinner" />);
  expect(html).toContain('class="cv-spinner acpmux-harness-spinner"');
});

test("a loading spinner (a harness check) never takes the working dot", () => {
  const html = renderToStaticMarkup(<Spinner loading />);
  expect(html).not.toContain("data-working");
  expect(html).not.toContain("cv-spinner__dot");
});

// Leo 2026-10-31: "what is this static symbol with a dot?" A working Spinner drew a still ring with
// a dot in its centre wherever conversation.css's spinner rules did not apply: the svg carries both
// the ring and the dot, and only a stylesheet hides the dot and turns the ring. The component now
// brings that default itself, so it holds on any page that draws it.
test("the spinner brings its own hidden dot and turning ring, not only conversation.css's", async () => {
  const dir = import.meta.dir;
  const source = await Bun.file(`${dir}/Spinner.tsx`).text();
  expect(source).toMatch(/^import "\.\/spinner\.css";$/m);
  const css = await Bun.file(`${dir}/spinner.css`).text();
  expect(css).toMatch(/\.cv-spinner__dot \{\s*display: none;/);
  expect(css).toMatch(/\.cv-spinner \{\s*animation: cmux-spin /);
  // Moved, not copied: one owner for each rule.
  const conversation = await Bun.file(`${dir}/conversation.css`).text();
  expect(conversation).not.toMatch(/^\.cv-spinner__dot \{/m);
  expect(conversation).not.toMatch(/\.cv-spinner \{\s*animation: cmux-spin /);
});

// The agent working-state mark is the settled thin arc turning smoothly, never the macOS activity
// indicator's segmented spokes stepping round (#29903 swapped them in; Leo 2026-11-01: "why
// did you make the spinner into this????").
test("agent work draws the settled turning arc, never stepping spokes", async () => {
  const working = renderToStaticMarkup(<Spinner />);
  expect(working).toContain("cv-spinner__arc");
  expect(working).not.toContain("cv-spinner__spokes");
  expect(working).not.toContain("<line");
  expect(renderToStaticMarkup(<Spinner loading />)).toContain("cv-spinner__arc");
  const dir = import.meta.dir;
  for (const sheet of ["spinner.css", "conversation.css"]) {
    const css = await Bun.file(`${dir}/${sheet}`).text();
    expect(css).not.toMatch(/\.cv-spinner\[data-working\][^{]*\{[^}]*steps\(/);
    expect(css).not.toContain("cv-spinner__spokes");
  }
});

test("supports every loading indicator style option", async () => {
  const arc = renderToStaticMarkup(<Spinner look="arc" />);
  expect(arc).toContain("cv-spinner__arc");

  const native = renderToStaticMarkup(<Spinner look="native" />);
  expect(native).toContain('data-spinner-style="native"');
  expect(native).toContain("cv-spinner__native");

  const dot = renderToStaticMarkup(<Spinner look="dot" />);
  expect(dot).toContain('data-spinner-style="dot"');
  expect(dot).toContain("cv-spinner__dot");

  const braille = renderToStaticMarkup(<Spinner look="braille" />);
  expect(braille).toContain('data-spinner-style="braille"');
  expect(braille).toContain("cv-spinner__braille");
  for (const char of ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]) {
    expect(braille).toContain(char);
  }

  const none = renderToStaticMarkup(<Spinner look="none" />);
  expect(none).toContain('data-spinner-style="none"');

  const css = await Bun.file(`${import.meta.dir}/spinner.css`).text();
  expect(css).toContain('data-status-indicator-style="dot"');
  expect(css).toContain('data-status-indicator-style="native"');
  expect(css).toContain('data-status-indicator-style="braille"');
  expect(css).toContain('data-status-indicator-style="none"');
});
