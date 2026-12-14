// The composer's annotations (annotations.ts): comments on reply text kept per chat, edited,
// deleted, and sent before the prompt as quoted context.
import { afterEach, expect, test } from "bun:test";
import {
  addAnnotation,
  annotationsOf,
  annotationsPrompt,
  clearAnnotations,
  editAnnotation,
  removeAnnotation,
} from "./annotations";

afterEach(() => {
  clearAnnotations("c1");
  clearAnnotations("c2");
});

test("adds, edits and deletes per chat; empty text or comment adds nothing", () => {
  const one = addAnnotation("Selected words", "Why this?", "c1")!;
  addAnnotation("Other", "More", "c1");
  expect(addAnnotation("  ", "x", "c1")).toBeUndefined();
  expect(addAnnotation("text", " ", "c1")).toBeUndefined();
  addAnnotation("Elsewhere", "Note", "c2");
  expect(annotationsOf("c1").map((a) => a.comment)).toEqual(["Why this?", "More"]);
  editAnnotation("c1", one.id, "Changed");
  expect(annotationsOf("c1")[0]!.comment).toBe("Changed");
  removeAnnotation("c1", one.id);
  expect(annotationsOf("c1").map((a) => a.text)).toEqual(["Other"]);
  expect(annotationsOf("c2")).toHaveLength(1);
});

test("the prompt carries each annotation as a numbered quote and comment", () => {
  const list = [
    { id: "a", text: "line one\nline two", comment: "Explain" },
    { id: "b", text: "x", comment: "Drop" },
  ];
  expect(annotationsPrompt("Thanks", list)).toBe(
    "Comments on your reply:\n\n1. On this part of your reply:\n> line one\n> line two\n\nExplain\n\n2. On this part of your reply:\n> x\n\nDrop\n\nThanks",
  );
  expect(annotationsPrompt("Hi", [])).toBe("Hi");
  expect(annotationsPrompt("", [list[1]!])).toBe(
    "Comments on your reply:\n\n1. On this part of your reply:\n> x\n\nDrop",
  );
});
