// l10n-allow-file: invented font names for a test, not shipped UI.
import { describe, expect, test } from "bun:test";
import { CHAT_FONT_FACES_KEY } from "../chatFontFaces";
import { chatDisplayVariables, resolveChatDisplay } from "../chatDisplay";
import { DEFAULT_TRANSCRIPT_LOOK, TRANSCRIPT_LOOK_KEY, TRANSCRIPT_LOOKS } from "../conversation/transcriptLook";
import { DRAWN_VARIABLES, fontFamilies, plainDisplay, plainVariables } from "./look";

/** A page's root with `attribute` on it and `variable` in its style; with neither, nothing of a look. */
const rootWith = ({ attribute, variable }: { attribute?: string; variable?: string } = {}) =>
  ({
    style: { getPropertyValue: (name: string) => (name === variable ? "#fff" : "") },
    hasAttribute: (name: string) => name === attribute,
  }) as unknown as HTMLElement;
const plain = (values: Record<string, unknown>, root = rootWith()) => plainDisplay(resolveChatDisplay(values), root);

describe("the Metal transcript's look", () => {
  test("of the display's variables, only the column and the code face are the app's to draw", () => {
    expect([...DRAWN_VARIABLES].sort()).toEqual(["--cv-column", "--cv-mono"]);
    expect(plainVariables({ "--cv-column": "100%", "--cv-mono": "Fern Code", "--cv-font": null })).toBe(true);
    // One the display sets that is not theirs, a variable added later too, is a look the app's rows lack.
    expect(plainVariables({ "--cv-not-known-yet": "1px" })).toBe(false);
    expect(plainVariables(chatDisplayVariables(resolveChatDisplay({}), 1))).toBe(true);
  });

  test("a width and a code font stay plain; a size, a font, a look and a pack's code face do not", () => {
    expect(plain({})).toBe(true);
    expect(plain({ "agentPane.display.width": 960 })).toBe(true);
    expect(plain({ "agentPane.display.fullWidth": true })).toBe(true);
    expect(plain({ "agentPane.display.code.family": "Fern Code" })).toBe(true);
    expect(plain({ "agentPane.display.font.size": 16 })).toBe(false);
    expect(plain({ "agentPane.display.font.preset": "serif" })).toBe(false);
    const other = TRANSCRIPT_LOOKS.find(({ name }) => name !== DEFAULT_TRANSCRIPT_LOOK)!.name;
    expect(plain({ [TRANSCRIPT_LOOK_KEY]: other })).toBe(false);
    // A pack's own code face draws without ligatures.
    const pack = {
      "agentPane.display.code.family": "Fern Code",
      [CHAT_FONT_FACES_KEY]: { "Fern Code": "data:font/woff2;base64,AA==" },
    };
    expect(plain(pack)).toBe(false);
  });

  test("a look on the root the display does not know of is not plain", () => {
    // The transcript's colour arm, and a high contrast colour.
    expect(plain({}, rootWith({ attribute: "data-transcript-color" }))).toBe(false);
    expect(plain({}, rootWith({ variable: "--cv-text" }))).toBe(false);
  });

  test("a computed font-family's families, in order and unquoted; generics as they are", () => {
    expect(fontFamilies('"SF Mono", Menlo, ui-monospace, monospace')).toEqual([
      "SF Mono",
      "Menlo",
      "ui-monospace",
      "monospace",
    ]);
    expect(fontFamilies(`'Fern \\'Code', "a, b",monospace`)).toEqual(["Fern 'Code", "a, b", "monospace"]);
    expect(fontFamilies("")).toEqual([]);
  });
});
