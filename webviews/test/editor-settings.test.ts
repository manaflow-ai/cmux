// The code editor's VS Code configurability (Lawrence 2026-10-19: "same level of configurability as
// vscode"): the `editor.*` keys resolve to Monaco options, and `editor.keybindings` (VS Code's and
// Zed's key strings, imported from their files) become Monaco keybinding rules. Pure: no Monaco.
import fs from "node:fs";
import path from "node:path";
import { expect, test } from "bun:test";
import { compositeOverOpaque, ensureOpaqueHex, hexAlpha, parseHexRgba } from "../src/pages/editor/colors";
import {
  EDITOR_DEFAULTS,
  EDITOR_STYLE_DEFAULTS,
  MONACO_THEME_VARIABLES,
  OPAQUE_MONACO_OVERLAY_KEYS,
  monacoOptions,
  resolveEditorChromeColors,
  resolveEditorSettings,
} from "../src/pages/editor/settings";
import {
  keybindingEntries,
  keybindingRules,
  parseKeySequence,
  type MonacoKeyApi,
} from "../src/pages/editor/vscodeKeys";

// Monaco's values (monaco-editor 0.57 `KeyMod`, `KeyCode`).
const api: MonacoKeyApi = {
  KeyMod: {
    CtrlCmd: 2048,
    Shift: 1024,
    Alt: 512,
    WinCtrl: 256,
    chord: (first, second) => (first | ((second & 0x0000ffff) << 16)) >>> 0,
  },
  KeyCode: {
    KeyL: 42,
    KeyK: 41,
    KeyZ: 56,
    Digit0: 21,
    UpArrow: 16,
    DownArrow: 18,
    Enter: 3,
    BracketLeft: 92,
    Minus: 88,
    Equal: 86,
    F1: 59,
    Slash: 90,
  },
};

test("VS Code and Zed key strings parse to Monaco keybindings", () => {
  expect(parseKeySequence("cmd+shift+l", api)).toBe(2048 | 1024 | 42);
  expect(parseKeySequence("cmd-shift-l", api)).toBe(2048 | 1024 | 42);
  expect(parseKeySequence("alt+z", api)).toBe(512 | 56);
  expect(parseKeySequence("option-up", api)).toBe(512 | 16);
  expect(parseKeySequence("ctrl+shift+down", api)).toBe(256 | 1024 | 18);
  expect(parseKeySequence("cmd+-", api)).toBe(2048 | 88);
  expect(parseKeySequence("cmd-=", api)).toBe(2048 | 86);
  expect(parseKeySequence("cmd+[", api)).toBe(2048 | 92);
  expect(parseKeySequence("f1", api)).toBe(59);
  expect(parseKeySequence("cmd+k cmd+0", api)).toBe(api.KeyMod.chord(2048 | 41, 2048 | 21));
  expect(parseKeySequence("hyper+l", api)).toBeNull();
  expect(parseKeySequence("cmd+numpad_add", api)).toBeNull();
  expect(parseKeySequence("a b c", api)).toBeNull();
});

test("editor.keybindings keeps VS Code's entries and drops what Monaco cannot run", () => {
  const entries = keybindingEntries([
    { key: "cmd+shift+l", command: "editor.action.selectHighlights", when: "editorTextFocus" },
    { key: "cmd+k cmd+0", command: "-editor.foldAll" },
    { key: "cmd+x", command: "rm -rf /" },
    { key: 5, command: "editor.action.commentLine" },
    "not an entry",
  ]);
  expect(entries).toEqual([
    { key: "cmd+shift+l", command: "editor.action.selectHighlights", when: "editorTextFocus" },
    { key: "cmd+k cmd+0", command: "-editor.foldAll" },
  ]);
  expect(keybindingRules([...entries, { key: "hyper+q", command: "editor.action.commentLine" }], api)).toEqual([
    { keybinding: 2048 | 1024 | 42, command: "editor.action.selectHighlights", when: "editorTextFocus" },
    { keybinding: api.KeyMod.chord(2048 | 41, 2048 | 21), command: "-editor.foldAll" },
  ]);
});

test("the new editor.* keys reach Monaco's options", () => {
  const settings = resolveEditorSettings({
    letterSpacing: 0.5,
    renderControlCharacters: false,
    matchBrackets: "near",
    mouseWheelZoom: true,
    cursorSmoothCaretAnimation: true,
    cursorSurroundingLines: 3,
    multiCursorModifier: "ctrlCmd",
    linkedEditing: true,
    quickSuggestions: { other: "on", comments: "off" },
    wordBasedSuggestions: "off",
    acceptSuggestionOnEnter: "smart",
    emptySelectionClipboard: false,
    find: { seedSearchStringFromSelection: "never" },
    guides: { bracketPairs: true },
    autoClosingBrackets: "never",
    trimTrailingWhitespace: true,
    insertFinalNewline: true,
  });
  const options = monacoOptions(settings, undefined, { readOnly: false, large: false, ariaLabel: "x" });
  expect(options.letterSpacing).toBe(0.5);
  expect(options.renderControlCharacters).toBe(false);
  expect(options.matchBrackets).toBe("near");
  expect(options.mouseWheelZoom).toBe(true);
  expect(options.cursorSmoothCaretAnimation).toBe("on");
  expect(options.cursorSurroundingLines).toBe(3);
  expect(options.multiCursorModifier).toBe("ctrlCmd");
  expect(options.linkedEditing).toBe(true);
  expect(options.quickSuggestions).toBe(true);
  expect(options.wordBasedSuggestions).toBe("off");
  expect(options.acceptSuggestionOnEnter).toBe("smart");
  expect(options.emptySelectionClipboard).toBe(false);
  expect(options.find).toEqual({ seedSearchStringFromSelection: "never" });
  expect((options.guides as { bracketPairs: boolean }).bracketPairs).toBe(true);
  // Close Quotes follows Close Brackets until it is set itself.
  expect(options.autoClosingQuotes).toBe("never");
  expect(resolveEditorSettings({ autoClosingBrackets: "never", autoClosingQuotes: true }).autoClosingQuotes).toBe(true);
  expect(settings.trimTrailingWhitespace).toBe(true);
  expect(settings.insertFinalNewline).toBe(true);
});

test("the cursor is a thin bar unless the user picks another style", () => {
  // User 2026-10-21: "monaco editor default thing cursor needs to be the default bar thing".
  const options = (section: Record<string, unknown>) =>
    monacoOptions(resolveEditorSettings(section), undefined, { readOnly: false, large: false, ariaLabel: "x" });
  expect(options({}).cursorStyle).toBe("line");
  expect(options({ cursorStyle: "beam" }).cursorStyle).toBe("line");
  expect(options({ cursorStyle: "block" }).cursorStyle).toBe("block");
});

test("an editor section without the new keys resolves as before", () => {
  const settings = resolveEditorSettings({});
  expect(settings).toEqual(EDITOR_DEFAULTS);
  const options = monacoOptions(settings, undefined, { readOnly: false, large: false, ariaLabel: "x" });
  expect(options.quickSuggestions).toBe(false);
  expect(options.wordBasedSuggestions).toBe("currentDocument");
  expect(options.autoClosingQuotes).toBe("languageDefined");
  // A large file keeps every costly feature off whatever the settings say.
  const large = monacoOptions(
    resolveEditorSettings({ quickSuggestions: true, guides: { bracketPairs: true } }),
    undefined,
    {
      readOnly: false,
      large: true,
      ariaLabel: "x",
    },
  );
  expect(large.quickSuggestions).toBe(false);
  expect((large.guides as { bracketPairs: boolean }).bracketPairs).toBe(false);
});

test("the editor types through its textarea, never Chromium's EditContext", () => {
  // The app's key router delivers typing only once a page reports an input, textarea or
  // contenteditable focused (PageInputReadiness); an EditContext element never qualifies.
  const options = monacoOptions(resolveEditorSettings(undefined), undefined, {
    readOnly: false,
    large: false,
    ariaLabel: "x",
  });
  expect(options.editContext).toBe(false);
});

test("editor.vimMode turns vim on; anything but a boolean keeps it off", () => {
  expect(EDITOR_DEFAULTS.vimMode).toBe(false);
  expect(resolveEditorSettings({}).vimMode).toBe(false);
  expect(resolveEditorSettings({ vimMode: true }).vimMode).toBe(true);
  expect(resolveEditorSettings({ vimMode: false }).vimMode).toBe(false);
  expect(resolveEditorSettings({ vimMode: "true" }).vimMode).toBe(false);
  expect(resolveEditorSettings({ vimMode: 1 }).vimMode).toBe(false);
});

test("hex color helpers parse and composite translucent colors onto an opaque base", () => {
  expect(parseHexRgba("#123")).toEqual([0x11, 0x22, 0x33, 0xff]);
  expect(parseHexRgba("#1230")).toEqual([0x11, 0x22, 0x33, 0x00]);
  expect(parseHexRgba("#181a20")).toEqual([0x18, 0x1a, 0x20, 0xff]);
  expect(parseHexRgba("#181a2080")).toEqual([0x18, 0x1a, 0x20, 0x80]);
  expect(parseHexRgba("not-a-color")).toBeNull();

  expect(hexAlpha("#00000000")).toBe(0);
  expect(hexAlpha("#181a20ff")).toBe(255);
  expect(hexAlpha("#181a20")).toBe(255);

  expect(compositeOverOpaque("#00000000", "#181a20ff")).toBe("#181a20ff");
  expect(compositeOverOpaque("#282c34ff", "#181a20ff")).toBe("#282c34ff");
  expect(compositeOverOpaque("#ffffff80", "#000000ff")).toBe("#808080ff");
  expect(ensureOpaqueHex("#00000000", "#181a2080")).toBe("#181a20ff");
  expect(ensureOpaqueHex(null, "#f5f5f7")).toBe("#f5f5f7ff");
});

test("sticky scroll and floating Monaco overlays always resolve to opaque colors (alpha = 255)", () => {
  // `--cmux-editor-background` defaults to transparent for wallpaper/glass panes and must NEVER
  // drive `editorStickyScroll.background` directly.
  const editorBgEntry = MONACO_THEME_VARIABLES.find(([variable]) => variable === "--cmux-editor-background");
  expect(editorBgEntry?.[1]).not.toContain("editorStickyScroll.background");
  expect(editorBgEntry?.[1]).not.toContain("editorStickyScrollGutter.background");
  expect(EDITOR_STYLE_DEFAULTS["--cmux-editor-sticky-scroll-background"]).toContain("--cmux-surface-solid");

  // Default transparent editor background over a dark solid page surface.
  const defaultChrome = resolveEditorChromeColors((variable) => {
    if (variable === "--cmux-editor-background") return "#00000000";
    if (variable === "--cmux-editor-sticky-scroll-background") return "#181a20ff";
    if (variable === "--cmux-editor-sticky-scroll-hover") return "#242730ff";
    if (variable === "--cmux-editor-widget-background") return "#1f222aff";
    return null;
  }, "#181a20ff");
  expect(defaultChrome["editor.background"]).toBe("#00000000");
  expect(defaultChrome["editorStickyScroll.background"]).toBe("#181a20ff");
  expect(defaultChrome["editorStickyScrollGutter.background"]).toBe("#181a20ff");
  expect(defaultChrome["editorStickyScrollHover.background"]).toBe("#242730ff");
  for (const key of OPAQUE_MONACO_OVERLAY_KEYS) {
    expect(defaultChrome[key]).toMatch(/^#[0-9a-f]{6}ff$/i);
    expect(hexAlpha(defaultChrome[key])).toBe(255);
  }

  // Even if a user theme sets sticky scroll or widget variables to transparent / semi-transparent,
  // every floating overlay color is composited onto the solid surface so scrolling lines never bleed.
  const translucentOverride = resolveEditorChromeColors((variable) => {
    if (variable === "--cmux-editor-background") return "#00000000";
    if (variable === "--cmux-editor-sticky-scroll-background") return "#10203080";
    if (variable === "--cmux-editor-sticky-scroll-hover") return "#ffffff14";
    if (variable === "--cmux-editor-widget-background") return "#00000000";
    return null;
  }, "#181a20ff");
  for (const key of OPAQUE_MONACO_OVERLAY_KEYS) {
    expect(translucentOverride[key]).toMatch(/^#[0-9a-f]{6}ff$/i);
    expect(hexAlpha(translucentOverride[key])).toBe(255);
  }

  // An opaque custom `--cmux-editor-background` without a separate sticky-scroll override carries
  // into sticky scroll while staying opaque.
  const customBg = resolveEditorChromeColors((variable) => {
    if (variable === "--cmux-editor-background") return "#282c34ff";
    if (variable === "--cmux-editor-sticky-scroll-background") return "#181a20ff";
    return null;
  }, "#181a20ff");
  expect(customBg["editorStickyScroll.background"]).toBe("#282c34ff");
  expect(customBg["editorStickyScrollGutter.background"]).toBe("#282c34ff");

  // An explicit custom `--cmux-editor-sticky-scroll-background` wins over `--cmux-editor-background`.
  const explicitSticky = resolveEditorChromeColors((variable) => {
    if (variable === "--cmux-editor-background") return "#282c34ff";
    if (variable === "--cmux-editor-sticky-scroll-background") return "#111318ff";
    return null;
  }, "#181a20ff");
  expect(explicitSticky["editorStickyScroll.background"]).toBe("#111318ff");
  expect(explicitSticky["editorStickyScrollGutter.background"]).toBe("#111318ff");
});

test("editor and files stylesheets keep Monaco sticky-scroll headers opaque", () => {
  const editorCss = fs.readFileSync(path.resolve(import.meta.dir, "../src/pages/editor/styles.css"), "utf8");
  expect(editorCss).toContain("--cmux-editor-sticky-scroll-background:");
  expect(editorCss).toMatch(/\.ed-host\s+\.monaco-editor\s+\.sticky-widget\s*\{[^}]*background-color:/s);

  const filesCss = fs.readFileSync(path.resolve(import.meta.dir, "../src/pages/files/styles.css"), "utf8");
  expect(filesCss).toContain(".fv-monaco .monaco-editor .sticky-widget-lines-scrollable");
});
