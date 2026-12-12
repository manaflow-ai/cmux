import { expect, test } from "bun:test";
import { raceToolsMenu } from "./menu";
import type { Translate } from "../i18n";

const t: Translate = (key) => key;
test("race opens from its conversation action", () => {
  let opened = false;
  const item = raceToolsMenu(() => {
    opened = true;
  }, t);
  if (!item || item === "separator") throw new Error("expected race action");
  expect(item.key).toBe("race");
  item.onSelect?.();
  expect(opened).toBe(true);
});

test("without an attached race-capable client no race action is offered", () => {
  expect(raceToolsMenu(undefined, t)).toBeUndefined();
});
