import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { JSDOM } from "jsdom";

const recorder = readFileSync(new URL("../../scripts/review-by-doing/recorder.js", import.meta.url), "utf8");

function record(gesture: (win: JSDOM["window"], editor: HTMLTextAreaElement) => void) {
  const { window } = new JSDOM(
    `<div class="monaco-editor"><textarea class="inputarea" data-testid="code"></textarea></div>
     <input data-testid="find" value="au"><input type="password">`,
    { runScripts: "outside-only" },
  );
  try {
    window.eval(recorder);
    window.__cmuxReview.start();
    const editor = window.document.querySelector("textarea")!;
    editor.focus();
    gesture(window, editor);
    return window.__cmuxReview.finish();
  } finally {
    window.close();
  }
}

test("a Monaco edit records the insertion even when its input area contains the rest of the file", () => {
  const steps = record((win, editor) => {
    let typed = "";
    for (const data of "fix") {
      typed += data;
      editor.value = `const label = "${typed}";\n// Unrelated draft`;
      editor.dispatchEvent(new win.InputEvent("input", { inputType: "insertText", data }));
    }
  });
  expect(steps).toEqual([{ type: "fix" }]);
});

test.each(["Home", "End", "PageUp", "PageDown", "F3"])("Monaco keeps %s between insertions", (key) => {
  for (const shiftKey of [false, true]) {
    const steps = record((win, editor) => {
      editor.dispatchEvent(new win.InputEvent("input", { inputType: "insertText", data: "a" }));
      editor.dispatchEvent(new win.KeyboardEvent("keydown", { key, shiftKey }));
      editor.dispatchEvent(new win.InputEvent("input", { inputType: "insertText", data: "b" }));
    });
    expect(steps).toEqual([{ type: "a" }, { press: shiftKey ? `Shift+${key}` : key }, { type: "b" }]);
  }
});

test("Monaco keeps key order and commits composed text once", () => {
  const steps = record((win, editor) => {
    editor.value = "surrounding text";
    const input = (inputType: string, data: string | null, isComposing = false) =>
      editor.dispatchEvent(new win.InputEvent("input", { inputType, data, isComposing }));
    input("insertText", "a");
    editor.dispatchEvent(new win.KeyboardEvent("keydown", { key: "Backspace" }));
    input("deleteContentBackward", null);
    editor.dispatchEvent(new win.KeyboardEvent("keydown", { key: "Delete" }));
    input("deleteContentForward", null);
    input("insertCompositionText", "e", true);
    input("insertCompositionText", "é", true);
    editor.dispatchEvent(new win.KeyboardEvent("keydown", { key: "Enter", isComposing: true }));
    editor.dispatchEvent(new win.CompositionEvent("compositionend", { data: "é" }));
  });
  expect(steps).toEqual([{ type: "a" }, { press: "Backspace" }, { press: "Delete" }, { type: "é" }]);
});

test("moving between the editor and Find preserves field fills and excludes passwords", () => {
  const steps = record((win, editor) => {
    const [find, password] = win.document.querySelectorAll("input");
    for (const field of [editor, find, editor, password]) {
      // Change targets without relying on a click or Tab to flush the previous step.
      field.value += "t";
      field.dispatchEvent(new win.InputEvent("input", { inputType: "insertText", data: "t" }));
    }
  });
  expect(steps).toEqual([{ type: "t" }, { type: "aut", into: { testId: "find" } }, { type: "t" }]);
});
