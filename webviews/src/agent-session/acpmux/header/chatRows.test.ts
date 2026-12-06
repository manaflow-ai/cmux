import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { deleteChatRow, moveMachineRow } from "./chatRows";

const t = ((key: string) => key) as Parameters<typeof deleteChatRow>[1];

test("Move to machine lists the host's Cloud targets and Bring Back Local", () => {
  const moved: string[] = [];
  let back = 0;
  const row = moveMachineRow(
    {
      move: true,
      bringBack: true,
      targets: [
        { id: "a", label: "Build Mac" },
        { id: "b", label: "Review Mac" },
      ],
    },
    { moveTo: (id) => moved.push(id), bringBack: () => back++ },
    t,
  );
  expect(row?.label).toBe("composer.moveToMenu");
  expect(row?.children?.map((child) => child.label)).toEqual(["Build Mac", "Review Mac", "composer.bringBackLocal"]);
  for (const child of row?.children ?? []) child.onSelect();
  expect(moved).toEqual(["a", "b"]);
  expect(back).toBe(1);
});

test("Move to… on a Cloud chat lists this Mac and the other machines, and greyed targets are left out", () => {
  const moved: string[] = [];
  const row = moveMachineRow(
    {
      move: false,
      bringBack: true,
      targets: [
        { id: "local", label: "", kind: "local" },
        { id: "vm-b", label: "gpu-box", kind: "cloud" },
        { id: "vm-c", label: "busy-box", kind: "cloud", reason: "Paused" },
      ],
    },
    { moveTo: (id) => moved.push(id), bringBack: () => moved.push("bringBack") },
    t,
  );
  expect(row?.label).toBe("composer.moveToMenu");
  // This Mac is a target: Bring Back Local is not listed twice.
  expect(row?.children?.map((child) => child.label)).toEqual(["composer.thisMac", "gpu-box"]);
  for (const child of row?.children ?? []) child.onSelect();
  expect(moved).toEqual(["local", "vm-b"]);
});

test("a Cloud chat's only move is named for itself, and nowhere to move draws no row", () => {
  const row = moveMachineRow(
    { move: false, bringBack: true, targets: [] },
    { moveTo: () => undefined, bringBack: () => undefined },
    t,
  );
  expect(row?.label).toBe("composer.bringBackLocal");
  expect(
    moveMachineRow(
      { move: true, bringBack: false, targets: [] },
      { moveTo: () => undefined, bringBack: () => undefined },
      t,
    ),
  ).toBeUndefined();
});

test("Delete asks through the delete dialog", () => {
  let asked = 0;
  const row = deleteChatRow(() => asked++, t);
  expect(row.key).toBe("delete");
  row.onSelect?.();
  expect(asked).toBe(1);
});

// The header's ⋯ menu holds only conversation-level actions (Fork, Hand off / Continue In, Share,
// Copy, Transcript view, Mark as Unread, Archive, Delete); tab chrome and debug tools live elsewhere.
test("the header's ⋯ menu keeps conversation-level actions and omits tab chrome", () => {
  const app = readFileSync(join(import.meta.dir, "../App.tsx"), "utf8");
  // AcpmuxPane's chatMenu builds its rows in pane/chatMenu.ts.
  const menu = readFileSync(join(import.meta.dir, "../pane/chatMenu.ts"), "utf8");
  const start = menu.indexOf("export function chatMenuItems(");
  const end = menu.indexOf("\n}\n", start);
  const chatMenu = menu.slice(start, end);
  expect(start).toBeGreaterThan(-1);
  for (const needle of [
    "forkMenuRows(",
    'key: "continue"',
    'key: "share"',
    "copyRow(",
    "chatDetailRow(",
    "...(markUnread ? [markUnread] : [])",
    "...(archive ? [archive] : [])",
    "deleteChatRow(",
  ])
    expect(chatMenu).toContain(needle);
  for (const removed of [
    'key: "rename"',
    'key: "pin"',
    "opensBesideRows(",
    "moveMachineRow(",
    'key: "newWindow"',
    'key: "inspector"',
    'key: "close"',
  ])
    expect(chatMenu).not.toContain(removed);
  // The title has no menu of its own any more.
  expect(app).not.toMatch(/titleMenu|<ThreadTitle[^>]*menu=/);
});
