// The place an adopt event carries (AgentPaneView+SessionAdopt.swift `adoptEventDetail`): its row's
// record (`seq`) comes along, so the adopted chat reads the page around it before it draws.
import { expect, test } from "bun:test";
import { carriedAnchor, sessionAdoption } from "./adoption";

test("an adopt event's place keeps its record, and one without a record still opens there", () => {
  const withSeq = sessionAdoption({ sessionId: "s-1", scrollAnchor: { rowId: "user-361", offset: 58.75, seq: 361 } })!;
  expect(carriedAnchor(withSeq)).toEqual({ sessionId: "s-1", rowId: "user-361", offset: 58.75, seq: 361 });
  const old = sessionAdoption({ sessionId: "s-1", scrollAnchor: { rowId: "user-361", offset: 58.75 } })!;
  expect(carriedAnchor(old)).toEqual({ sessionId: "s-1", rowId: "user-361", offset: 58.75 });
  const bad = sessionAdoption({ sessionId: "s-1", scrollAnchor: { rowId: "user-361", offset: 1, seq: "x" } })!;
  expect(carriedAnchor(bad)).toEqual({ sessionId: "s-1", rowId: "user-361", offset: 1 });
});
