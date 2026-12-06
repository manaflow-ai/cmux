// The New Tab ghost (composer/ghostText.ts) shows only while the field's text is the text the page computed it
// for, with the caret at its end: what Tab and Backspace act on is what shows (review of the New Tab prediction
// PR: a doc change that left the text as it was hid a ghost the page still acted on).
import { describe, expect, test } from "bun:test";
import { Schema } from "@milkdown/kit/prose/model";
import { EditorState, TextSelection } from "@milkdown/kit/prose/state";
import type { DecorationSet } from "@milkdown/kit/prose/view";
import {
  ghostDecorations,
  ghostKey,
  ghostSource,
  ghostTextPlugin,
} from "../src/agent-session/acpmux/composer/ghostText";

const schema = new Schema({
  nodes: { doc: { content: "paragraph+" }, paragraph: { content: "text*" }, text: {} },
});
const doc = (text: string) =>
  schema.node("doc", null, [schema.node("paragraph", null, text ? [schema.text(text)] : [])]);
const stateOf = (text: string, caret = text.length) => {
  const state = EditorState.create({ doc: doc(text) });
  return state.apply(state.tr.setSelection(TextSelection.create(state.doc, 1 + caret)));
};
const shown = (state: EditorState, ghost: { suffix: string; text: string }) =>
  ghostDecorations(state, ghost)?.find().length ?? 0;

describe("ghostDecorations", () => {
  const ghost = { suffix: "ail.com", text: "gm" };
  test("drawn at the caret when the text is the ghost's", () => expect(shown(stateOf("gm"), ghost)).toBe(1));
  test("none for another text (a key before the page ranks again)", () => expect(shown(stateOf("gma"), ghost)).toBe(0));
  test("none with the caret inside the text", () => expect(shown(stateOf("gm", 1), ghost)).toBe(0));
  test("none for an empty suffix", () => expect(shown(stateOf("gm"), { suffix: "", text: "gm" })).toBe(0));
});

describe("ghostTextPlugin", () => {
  test("a change that keeps the text keeps the ghost; one that changes it hides it until the page sets it again", () => {
    const source = ghostSource();
    const plugin = ghostTextPlugin(source);
    let state = EditorState.create({ doc: doc("gm"), plugins: [plugin] });
    state = state.apply(
      state.tr.setSelection(TextSelection.create(state.doc, 3)).setMeta(ghostKey, { suffix: "ail.com", text: "gm" }),
    );
    const count = (s: EditorState) =>
      (plugin.props.decorations?.call(plugin, s) as DecorationSet | null | undefined)?.find().length ?? 0;
    expect(count(state)).toBe(1);
    // The same text written again (an inline token's redraw): the ghost stays.
    state = state.apply(state.tr.insertText("gm", 1, 3));
    expect(count(state)).toBe(1);
    // A typed letter: hidden at once.
    state = state.apply(state.tr.insertText("a", 3));
    expect(count(state)).toBe(0);
  });

  test("the source tells the field only when the ghost or its text changes", () => {
    const source = ghostSource();
    let told = 0;
    source.subscribe(() => (told += 1));
    source.set("ail.com", "gm");
    source.set("ail.com", "gm");
    source.set("ail.com", " gm");
    source.set("", "gma");
    source.set("", "gmai");
    expect(told).toBe(3);
  });
});
