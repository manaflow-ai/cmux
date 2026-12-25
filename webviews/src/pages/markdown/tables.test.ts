import { afterAll, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { Editor, defaultValueCtx, editorViewCtx, rootCtx, serializerCtx } from "@milkdown/kit/core";
import { commonmark } from "@milkdown/kit/preset/commonmark";
import { gfm } from "@milkdown/kit/preset/gfm";
import { history, undo } from "@milkdown/kit/prose/history";
import type { Node as ProseNode } from "@milkdown/kit/prose/model";
import { TextSelection } from "@milkdown/kit/prose/state";
import { CellSelection, TableMap } from "@milkdown/kit/prose/tables";
import type { EditorView } from "@milkdown/kit/prose/view";
import { $prose } from "@milkdown/kit/utils";
import {
  runTableAction,
  selectTableCellForTarget,
  tableEditCapabilities,
  tableKeyDown,
  type TableAction,
} from "./tables";

const scope = globalThis as Record<string, unknown>;
const domKeys = [
  "window",
  "document",
  "navigator",
  "Node",
  "Element",
  "HTMLElement",
  "HTMLTableCellElement",
  "Text",
  "DocumentFragment",
  "Range",
  "DOMParser",
  "MutationObserver",
  "getComputedStyle",
  "KeyboardEvent",
] as const;
const saved = domKeys.map((key) => [key, key in scope, scope[key]] as const);
let dom: JSDOM;

beforeAll(() => {
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "https://cmux.test/" });
  for (const key of domKeys) {
    if (key in dom.window) scope[key] = (dom.window as unknown as Record<string, unknown>)[key];
  }
});

afterAll(() => {
  dom.window.close();
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
});

async function makeEditor(markdown: string, editable = true) {
  const root = document.createElement("div");
  document.body.appendChild(root);
  const editor = await Editor.make()
    .config((ctx) => {
      ctx.set(rootCtx, root);
      ctx.set(defaultValueCtx, markdown);
    })
    .use(commonmark)
    .use(gfm)
    .use($prose(() => history()))
    .create();
  const view = editor.ctx.get(editorViewCtx);
  if (!editable) view.setProps({ editable: () => false });
  const serialize = () => editor.ctx.get(serializerCtx)(view.state.doc).trim();
  const destroy = async () => {
    await editor.destroy();
    root.remove();
  };
  return { editor, view, root, serialize, destroy };
}

function findFirstTable(doc: ProseNode): { node: ProseNode; pos: number } {
  let found: { node: ProseNode; pos: number } | null = null;
  doc.descendants((node, pos) => {
    if (node.type.name === "table" && !found) {
      found = { node, pos };
      return false;
    }
    return true;
  });
  if (!found) throw new Error("expected a table in document");
  return found;
}

function focusCell(view: EditorView, row: number, col: number) {
  const table = findFirstTable(view.state.doc);
  const map = TableMap.get(table.node);
  const cellPos = table.pos + 1 + map.map[row * map.width + col]!;
  view.dispatch(view.state.tr.setSelection(TextSelection.near(view.state.doc.resolve(cellPos + 1), 1)));
}

function selectCellRange(view: EditorView, r1: number, c1: number, r2: number, c2: number) {
  const table = findFirstTable(view.state.doc);
  const map = TableMap.get(table.node);
  const anchor = view.state.doc.resolve(table.pos + 1 + map.map[r1 * map.width + c1]!);
  const head = view.state.doc.resolve(table.pos + 1 + map.map[r2 * map.width + c2]!);
  view.dispatch(view.state.tr.setSelection(new CellSelection(anchor, head)));
}

function keyEvent(key: string, mods: Partial<KeyboardEventInit> = {}): KeyboardEvent {
  return new KeyboardEvent("keydown", { key, bubbles: true, cancelable: true, ...mods });
}

test("Cmd-A twice then Backspace or Delete removes the whole table without leaving a ghost grid", async () => {
  for (const deleteKey of ["Backspace", "Delete"] as const) {
    const { view, serialize, destroy } = await makeEditor("| H1 | H2 |\n| --- | --- |\n| A1 | A2 |");
    try {
      focusCell(view, 1, 0);
      // 1st Cmd-A selects the cell's text.
      expect(tableKeyDown(view, keyEvent("a", { metaKey: true }), view.state.schema)).toBe(true);
      expect(view.state.selection instanceof CellSelection).toBe(false);
      // 2nd Cmd-A selects every cell of the table.
      expect(tableKeyDown(view, keyEvent("a", { metaKey: true }), view.state.schema)).toBe(true);
      expect(view.state.selection instanceof CellSelection).toBe(true);
      // Backspace / Delete removes the whole table cleanly.
      expect(tableKeyDown(view, keyEvent(deleteKey), view.state.schema)).toBe(true);
      expect(serialize()).toBe("");
      expect(view.state.doc.toString()).toBe("doc(paragraph)");
      // Undo restores the whole table in one step.
      expect(undo(view.state, view.dispatch)).toBe(true);
      expect(serialize()).toBe("| H1 | H2 |\n| -- | -- |\n| A1 | A2 |");
    } finally {
      await destroy();
    }
  }
});

test("whole-table Backspace between paragraphs removes only the table", async () => {
  const { view, serialize, destroy } = await makeEditor("Before\n\n| H1 | H2 |\n| --- | --- |\n| A1 | A2 |\n\nAfter");
  try {
    selectCellRange(view, 0, 0, 1, 1);
    expect(tableKeyDown(view, keyEvent("Backspace"), view.state.schema)).toBe(true);
    expect(serialize()).toBe("Before\n\nAfter");
  } finally {
    await destroy();
  }
});

test("partial CellSelection Backspace does not delete the whole table", async () => {
  const { view, serialize, destroy } = await makeEditor("| H1 | H2 |\n| --- | --- |\n| A1 | A2 |\n| B1 | B2 |");
  try {
    selectCellRange(view, 1, 0, 1, 1);
    expect(tableKeyDown(view, keyEvent("Backspace"), view.state.schema)).toBe(false);
    expect(serialize()).toContain("| H1 | H2 |");
  } finally {
    await destroy();
  }
});

test("whole-table Backspace does not mutate a read-only editor", async () => {
  const { view, serialize, destroy } = await makeEditor("| H1 | H2 |\n| --- | --- |\n| A1 | A2 |", false);
  try {
    selectCellRange(view, 0, 0, 1, 1);
    expect(tableKeyDown(view, keyEvent("Backspace"), view.state.schema)).toBe(true);
    expect(serialize()).toBe("| H1 | H2 |\n| -- | -- |\n| A1 | A2 |");
  } finally {
    await destroy();
  }
});

test("tableEditCapabilities reflects GFM header, body-row, and column constraints", async () => {
  // 3x2 table with surrounding paragraph
  const threeByTwo = await makeEditor("Outside\n\n| H1 | H2 |\n| --- | --- |\n| A1 | A2 |\n| B1 | B2 |");
  try {
    threeByTwo.view.dispatch(
      threeByTwo.view.state.tr.setSelection(TextSelection.near(threeByTwo.view.state.doc.resolve(1))),
    );
    expect(tableEditCapabilities(threeByTwo.view.state)).toEqual({
      inTable: false,
      canAddRowAbove: false,
      canDeleteRow: false,
      canDeleteColumn: false,
    });

    focusCell(threeByTwo.view, 0, 0);
    expect(tableEditCapabilities(threeByTwo.view.state)).toEqual({
      inTable: true,
      canAddRowAbove: false,
      canDeleteRow: false,
      canDeleteColumn: true,
    });

    focusCell(threeByTwo.view, 1, 0);
    expect(tableEditCapabilities(threeByTwo.view.state)).toEqual({
      inTable: true,
      canAddRowAbove: true,
      canDeleteRow: true,
      canDeleteColumn: true,
    });

    // Multi-row selection covering all body rows cannot delete every body row.
    selectCellRange(threeByTwo.view, 1, 0, 2, 0);
    expect(tableEditCapabilities(threeByTwo.view.state).canDeleteRow).toBe(false);

    // Multi-column selection covering every column cannot delete every column.
    selectCellRange(threeByTwo.view, 1, 0, 1, 1);
    expect(tableEditCapabilities(threeByTwo.view.state).canDeleteColumn).toBe(false);
  } finally {
    await threeByTwo.destroy();
  }

  // 2x2 table (header + 1 body row): cannot delete the sole body row.
  const twoByTwo = await makeEditor("| H1 | H2 |\n| --- | --- |\n| A1 | A2 |");
  try {
    focusCell(twoByTwo.view, 1, 0);
    expect(tableEditCapabilities(twoByTwo.view.state)).toEqual({
      inTable: true,
      canAddRowAbove: true,
      canDeleteRow: false,
      canDeleteColumn: true,
    });
  } finally {
    await twoByTwo.destroy();
  }

  // 3x1 table (1 column): cannot delete the sole column.
  const threeByOne = await makeEditor("| H1 |\n| --- |\n| A1 |\n| B1 |");
  try {
    focusCell(threeByOne.view, 1, 0);
    expect(tableEditCapabilities(threeByOne.view.state)).toEqual({
      inTable: true,
      canAddRowAbove: true,
      canDeleteRow: true,
      canDeleteColumn: false,
    });
  } finally {
    await threeByOne.destroy();
  }
});

test("every runTableAction produces valid GFM Markdown and respects header safety", async () => {
  const sample = "| H1 | H2 |\n| :--- | ---: |\n| A1 | A2 |\n| B1 | B2 |";
  const cases: Array<{
    name: string;
    row: number;
    col: number;
    action: TableAction;
    applied: boolean;
    expected: string;
  }> = [
    {
      name: "addRowBefore on header row is refused safely",
      row: 0,
      col: 0,
      action: "addRowBefore",
      applied: false,
      expected: "| H1 | H2 |\n| :- | -: |\n| A1 | A2 |\n| B1 | B2 |",
    },
    {
      name: "addRowBefore on body row inserts aligned body row above",
      row: 1,
      col: 0,
      action: "addRowBefore",
      applied: true,
      expected: "| H1 | H2 |\n| :- | -: |\n|    |    |\n| A1 | A2 |\n| B1 | B2 |",
    },
    {
      name: "addRowAfter on header row inserts aligned body row below header",
      row: 0,
      col: 1,
      action: "addRowAfter",
      applied: true,
      expected: "| H1 | H2 |\n| :- | -: |\n|    |    |\n| A1 | A2 |\n| B1 | B2 |",
    },
    {
      name: "addRowAfter on body row inserts aligned body row below",
      row: 1,
      col: 0,
      action: "addRowAfter",
      applied: true,
      expected: "| H1 | H2 |\n| :- | -: |\n| A1 | A2 |\n|    |    |\n| B1 | B2 |",
    },
    {
      name: "addColumnBefore from body cell inserts column to the left",
      row: 1,
      col: 1,
      action: "addColumnBefore",
      applied: true,
      expected: "| H1 |    | H2 |\n| :- | :- | -: |\n| A1 |    | A2 |\n| B1 |    | B2 |",
    },
    {
      name: "addColumnAfter from header cell inserts column to the right",
      row: 0,
      col: 1,
      action: "addColumnAfter",
      applied: true,
      expected: "| H1 | H2 |    |\n| :- | -: | :- |\n| A1 | A2 |    |\n| B1 | B2 |    |",
    },
    {
      name: "deleteRow on header row is refused safely",
      row: 0,
      col: 0,
      action: "deleteRow",
      applied: false,
      expected: "| H1 | H2 |\n| :- | -: |\n| A1 | A2 |\n| B1 | B2 |",
    },
    {
      name: "deleteRow on body row removes that row",
      row: 1,
      col: 0,
      action: "deleteRow",
      applied: true,
      expected: "| H1 | H2 |\n| :- | -: |\n| B1 | B2 |",
    },
    {
      name: "deleteColumn removes that column",
      row: 2,
      col: 0,
      action: "deleteColumn",
      applied: true,
      expected: "| H2 |\n| -: |\n| A2 |\n| B2 |",
    },
    {
      name: "deleteTable removes the entire table",
      row: 1,
      col: 0,
      action: "deleteTable",
      applied: true,
      expected: "",
    },
  ];

  for (const tc of cases) {
    const { view, serialize, destroy } = await makeEditor(sample);
    try {
      focusCell(view, tc.row, tc.col);
      expect(runTableAction(view, tc.action), tc.name).toBe(tc.applied);
      expect(serialize(), tc.name).toBe(tc.expected);
    } finally {
      await destroy();
    }
  }
});

test("selectTableCellForTarget resolves the right-clicked cell, preserves intra-cell/CellSelection, and ignores non-table clicks", async () => {
  const { view, root, serialize, destroy } = await makeEditor(
    "Hello\n\n| H1 | H2 |\n| --- | --- |\n| A1 | A2 |\n| B1 | B2 |",
  );
  try {
    // Caret starts outside the table in "Hello".
    view.dispatch(view.state.tr.setSelection(TextSelection.near(view.state.doc.resolve(1))));
    const cells = [...root.querySelectorAll("th, td")];
    const b2 = cells.find((cell) => cell.textContent === "B2")!;
    const h1 = cells.find((cell) => cell.textContent === "H1")!;
    const outsideParagraph = root.querySelector(".ProseMirror > p")!;

    // Right-clicking B2 moves selection to B2 and reports body-row capabilities.
    const b2Caps = selectTableCellForTarget(view, { target: b2, clientX: 0, clientY: 0, buttons: 2 });
    expect(b2Caps).toEqual({ inTable: true, canAddRowAbove: true, canDeleteRow: true, canDeleteColumn: true });
    expect(view.state.selection.$head.parent.textContent).toBe("B2");

    // Highlight text inside B2 and right-click B2's text node: preserves selection.
    const from = view.state.selection.$head.start();
    const to = view.state.selection.$head.end();
    view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, from, to)));
    const b2Text = b2.querySelector("p")!.firstChild!;
    expect(selectTableCellForTarget(view, { target: b2Text, clientX: 0, clientY: 0, buttons: 2 })?.inTable).toBe(true);
    expect(view.state.selection.from).toBe(from);
    expect(view.state.selection.to).toBe(to);

    // Right-clicking H1 moves selection to H1 and hides Add Row Above / Delete Row.
    const h1Caps = selectTableCellForTarget(view, { target: h1, clientX: 0, clientY: 0, buttons: 2 });
    expect(h1Caps).toEqual({ inTable: true, canAddRowAbove: false, canDeleteRow: false, canDeleteColumn: true });
    expect(view.state.selection.$head.parent.textContent).toBe("H1");

    // CellSelection covering whole table is preserved when right-clicking a cell inside it.
    selectCellRange(view, 0, 0, 2, 1);
    expect(selectTableCellForTarget(view, { target: b2, clientX: 0, clientY: 0, buttons: 2 })?.inTable).toBe(true);
    expect(view.state.selection instanceof CellSelection).toBe(true);

    // Right-clicking the outside paragraph returns null even though selection is in the table.
    expect(selectTableCellForTarget(view, { target: outsideParagraph, clientX: 0, clientY: 0, buttons: 2 })).toBeNull();

    // Move caret back to H1, then right-clicking B2 selects B2 and deleteRow removes row B (B1 | B2), not row A.
    focusCell(view, 0, 0);
    selectTableCellForTarget(view, { target: b2, clientX: 0, clientY: 0, buttons: 2 });
    expect(runTableAction(view, "deleteRow")).toBe(true);
    expect(serialize()).toBe("Hello\n\n| H1 | H2 |\n| -- | -- |\n| A1 | A2 |");
  } finally {
    await destroy();
  }
});
