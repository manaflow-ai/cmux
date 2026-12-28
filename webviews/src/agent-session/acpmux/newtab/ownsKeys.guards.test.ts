import { afterAll, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { ownsKeys } from "./NewTabScreen";

let dom: JSDOM;

beforeAll(() => {
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
});

afterAll(() => {
  dom.window.close();
});

describe("NewTabScreen ownsKeys guards", () => {
  test("treats alertdialog and nested contenteditable descendants as owning keys", () => {
    const doc = dom.window.document;
    const alertDialog = doc.createElement("div");
    alertDialog.setAttribute("role", "alertdialog");
    const alertBtn = doc.createElement("button");
    alertDialog.append(alertBtn);

    const editable = doc.createElement("div");
    editable.setAttribute("contenteditable", "");
    const editableChild = doc.createElement("span");
    editable.append(editableChild);

    const nonEditable = doc.createElement("div");
    nonEditable.setAttribute("contenteditable", "false");

    const plain = doc.createElement("div");
    doc.body.append(alertDialog, editable, nonEditable, plain);

    expect(ownsKeys(alertBtn)).toBe(true);
    expect(ownsKeys(editableChild)).toBe(true);
    expect(ownsKeys(nonEditable)).toBe(false);
    expect(ownsKeys(plain)).toBe(false);
  });
});
