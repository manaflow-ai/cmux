// `cmux.acpmux.rowInsetPx` (transcript/RowInsetPx.ts): the rows' insets resolved once on the thread from the column
// tokens' -cq twins (conversation.css). Each token that reads 100% (or a token that does) has its twin in the same
// rule, the same text over 100cqi and the twins, so the flag's rows sit where the calc puts them. A new or changed
// column declaration without its twin fails here; the browser parity of the boxes is
// test/row-inset-px-parity.browser.test.ts.
import { describe, expect, test } from "bun:test";
import fs from "node:fs";
import path from "node:path";

const SRC = path.resolve(import.meta.dir, "../src/agent-session/acpmux");
const FILES = [
  "conversation/conversation.css",
  "chatMinimap/chatMinimap.css",
  "computerUse/computerUsePreview.css",
  "session-info/sessionInfo.css",
];
const TOKENS = ["--cv-column", "--cv-inset", "--cv-inset-end", "--cv-lead-outset"] as const;

/// Declarations of `name` in each rule, by the rule's selector: CSS is read rule by rule, comments out.
function declarations(css: string): { selector: string; decls: Map<string, string> }[] {
  const text = css.replace(/\/\*[\s\S]*?\*\//g, "");
  const out: { selector: string; decls: Map<string, string> }[] = [];
  const rule = /([^{}]+)\{([^{}]*)\}/g;
  for (let m = rule.exec(text); m; m = rule.exec(text)) {
    const decls = new Map<string, string>();
    for (const part of m[2]!.split(/;(?![^(]*\))/)) {
      const i = part.indexOf(":");
      if (i < 0) continue;
      decls.set(
        part.slice(0, i).trim(),
        part
          .slice(i + 1)
          .replace(/\s+/g, " ")
          .trim(),
      );
    }
    out.push({ selector: m[1]!.trim(), decls });
  }
  return out;
}

const twinOf = (value: string) =>
  value.replace(/100%/g, "100cqi").replace(/var\((--cv-(?:column|inset|inset-end|lead-outset))([,)])/g, "var($1-cq$2");

describe("row inset -cq twins", () => {
  for (const file of FILES) {
    const css = fs.readFileSync(path.join(SRC, file), "utf8");
    for (const { selector, decls } of declarations(css))
      for (const token of TOKENS) {
        const value = decls.get(token);
        // A declaration whose value holds no 100% and reads no column token needs no twin (a fixed px, say).
        if (value === undefined || (!value.includes("100%") && !/var\(--cv-(column|inset)/.test(value))) continue;
        test(`${file} ${selector} ${token}`, () => {
          expect(decls.get(`${token}-cq`)).toBe(twinOf(value));
        });
      }
  }

  test("chatDisplay.ts writes --cv-column-cq beside --cv-column", () => {
    const ts = fs.readFileSync(path.join(SRC, "chatDisplay.ts"), "utf8");
    const block = (name: string) => {
      const start = ts.indexOf(`"${name}": display.fullWidth`);
      expect(start).toBeGreaterThan(-1);
      return ts.slice(start + name.length + 2, ts.indexOf("\n    //", start + 1) >>> 0).split(",\n")[0]!;
    };
    expect(block("--cv-column-cq")).toBe(twinOf(block("--cv-column")));
  });
});
