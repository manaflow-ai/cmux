// Shared documents' readers (sharedDocModel.ts): `_acpmux/team/docs` and `_acpmux/team/doc` narrow
// to their shapes, a poll without a body keeps the last one, and a refusal names why (doc_store.rs).
import { expect, test } from "bun:test";
import { docReason, readDoc, readDocs } from "./sharedDocModel";

const page = {
  access: "open",
  id: "d",
  title: "T",
  kind: { kind: "rfdDraft", repo: "hq", path: "rfd/0170.md" },
  ownerName: "Ada",
  revision: 2,
  role: "suggest",
  body: "hello",
  isOwner: false,
  canSuggest: true,
  suggestions: [],
  viewers: [],
  requests: [],
  grants: [],
};

test("the list reads its rows, or nothing from another shape", () => {
  expect(readDocs({ docs: [{ id: "d" }] })).toHaveLength(1);
  expect(readDocs({ hits: [] })).toBeUndefined();
});

test("a poll without a body keeps the one the view has", () => {
  const first = readDoc(page);
  expect(first?.access === "open" && first.rfdDraft).toBe(true);
  const { body: _omitted, ...poll } = page;
  const next = readDoc({ ...poll, revision: 2 }, first);
  expect(next?.access === "open" ? next.body : undefined).toBe("hello");
  const other = readDoc({ ...poll, id: "e" }, first);
  expect(other?.access === "open" ? other.body : "set").toBeUndefined();
});

test("a locked page offers a request", () => {
  expect(readDoc({ access: "locked", id: "d", title: "T", canRequest: true })).toEqual({
    access: "locked",
    id: "d",
    title: "T",
    canRequest: true,
    requested: false,
  });
  expect(readDoc({ access: "other", id: "d" })).toBeUndefined();
});

test("a refusal names its reason", () => {
  expect(docReason({ data: { reason: "doc_stale" } })).toBe("stale");
  expect(docReason({ data: { reason: "doc_not_visible" } })).toBe("notVisible");
  expect(docReason({ data: { reason: "doc_too_many_suggestions" } })).toBe("refused");
  expect(docReason({ data: { reason: "team_messaging_disabled" } })).toBe("off");
});
