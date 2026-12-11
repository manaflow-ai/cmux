// Settings > a section header's actions (GroupHeader), in the refined look. Regression (issue 74462):
// the look's button rule drew text buttons 30 px tall but skipped icon buttons, which kept the 28 px
// control row and the header's top edge, so Cloud Environments' Refresh sat 1 px high and 2 px short
// beside Add environment. The icon button must take the text buttons' height, the actions must center
// on one line, and the lead-in must start on its title's edge.
import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";

const css = readFileSync(new URL("./look.css", import.meta.url), "utf8").replace(/\/\*[\s\S]*?\*\//g, "");

function declarations(selector: string): Map<string, string> {
  const at = css.indexOf(`${selector} {`);
  expect(at, `look.css has a rule for ${selector}`).toBeGreaterThanOrEqual(0);
  const body = css.slice(css.indexOf("{", at) + 1, css.indexOf("}", at));
  return new Map(
    body
      .split(";")
      .map((part) => part.split(":").map((s) => s.trim()))
      .filter(([name, value]) => name && value)
      .map(([name, value]) => [name!, value!]),
  );
}

const textButtonHeight = () => {
  const head = ':root[data-settings-look="refined"] .settings .ui-button.ui-btn:not([data-icon]';
  const at = css.indexOf(head);
  expect(at).toBeGreaterThanOrEqual(0);
  const body = css.slice(css.indexOf("{", at) + 1, css.indexOf("}", at));
  return /(?:^|;)\s*height:\s*([^;]+)/.exec(body)![1]!.trim();
};

test("a header's icon button is as tall as its text buttons and the actions share one center", () => {
  const icon = declarations(
    ':root[data-settings-look="refined"] .settings .group-actions > .ui-button.ui-btn[data-icon]',
  );
  const height = textButtonHeight();
  expect(icon.get("height")).toBe(height);
  expect(icon.get("min-height")).toBe(height);
  expect(icon.get("width")).toBe(height);
  expect(declarations(':root[data-settings-look="refined"] .settings .group-actions').get("align-items")).toBe(
    "center",
  );
});

test("a header's lead-in starts on its title's edge", () => {
  const title = /\.settings \.group-title \{[^}]*margin:\s*0 (var\(--grid-half-step\))/.exec(css);
  expect(title).not.toBeNull();
  const help = declarations(':root[data-settings-look="refined"] .settings .group-header .group-heading > .row-help');
  expect(help.get("margin-inline-start")).toBe(title![1]);
});
