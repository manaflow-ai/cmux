import { expect, test } from "bun:test";
import { renderToStaticMarkup } from "react-dom/server";
import { ComposerHistoryLoadDot } from "./ComposerHistoryLoadDot";

test("history load cue is a silent footer dot with no transcript text", () => {
  const markup = renderToStaticMarkup(<ComposerHistoryLoadDot />);
  expect(markup).toBe('<span class="acpmux-composer-history-load-dot" aria-hidden="true"></span>');
  expect(markup).not.toContain("Loading");
  expect(markup).not.toContain("Loaded");
});
