import { expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { importWithDom } from "../../test/support/importWithDom";

const { labelGutterUtilityButton } = await importWithDom(() => import("./gutterUtilityLabel"));

function numberCell(withButton: boolean): Element {
  const { document } = new JSDOM("<!doctype html><body></body>").window;
  const cell = document.createElement("div");
  if (withButton) {
    const slot = document.createElement("div");
    slot.setAttribute("data-gutter-utility-slot", "");
    const button = document.createElement("button");
    button.setAttribute("data-utility-button", "");
    slot.appendChild(button);
    cell.appendChild(slot);
  }
  return cell;
}

test("names the gutter plus button so it reads as Add comment", () => {
  const cell = numberCell(true);
  labelGutterUtilityButton(cell, "Add comment");
  expect(cell.querySelector("[data-utility-button]")?.getAttribute("aria-label")).toBe("Add comment");
});

test("follows the localized label", () => {
  const cell = numberCell(true);
  labelGutterUtilityButton(cell, "Add comment");
  labelGutterUtilityButton(cell, "Kommentar hinzufügen");
  expect(cell.querySelector("[data-utility-button]")?.getAttribute("aria-label")).toBe("Kommentar hinzufügen");
});

test("does nothing when the line has no button or no cell", () => {
  const cell = numberCell(false);
  labelGutterUtilityButton(cell, "Add comment");
  labelGutterUtilityButton(undefined, "Add comment");
  expect(cell.innerHTML).toBe("");
});
