import { expect, test } from "bun:test";
import { forkMenuRows } from "./forkMenu";

test("header Fork is a single immediate row, with Option-click opening destination selection", () => {
  let forks = 0;
  const destinations: number[] = [];
  const rows = forkMenuRows(
    42,
    () => {
      forks++;
    },
    (key) => key,
    (seq) => {
      destinations.push(seq);
      return true;
    },
  );
  expect(rows).toHaveLength(1);
  const primary = rows[0];
  if (!primary || primary === "separator") throw new Error("missing fork row");
  expect(primary.key).toBe("fork");
  expect(primary.children).toBeUndefined();
  // The ··· menu's Fork takes no letter: typing "fo" there is its typeahead, never a fork.
  expect(primary.accelerator).toBeUndefined();
  primary.onSelect?.();
  expect(forks).toBe(1);
  expect(destinations).toEqual([]);
  primary.onSelect?.({ altKey: true } as Parameters<NonNullable<typeof primary.onSelect>>[0]);
  expect(destinations).toEqual([42]);
  expect(forks).toBe(1);
});
