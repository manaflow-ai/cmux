// The takeaway rule (transcript motion model step 9, "The daemon owns shape"). The cases came from
// the removed acpmux-book translator's shared fixture; they now live beside this test and pin the
// page's `isTakeaway`.
import { expect, test } from "bun:test";
import cases from "./takeawayCases.json";
import { isTakeaway } from "./turns";

test("the page's takeaway rule agrees with the daemon's on every shared case", () => {
  expect(cases.length).toBeGreaterThan(20);
  const differ = cases.filter(
    (entry) => isTakeaway({ id: "r", version: 1, at: 0, kind: "assistant", text: entry.text }) !== entry.takeaway,
  );
  expect(differ).toEqual([]);
});
