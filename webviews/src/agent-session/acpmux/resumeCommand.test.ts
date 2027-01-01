import { expect, test } from "bun:test";
import { resumeSearch, runResume } from "./resumeCommand";

const t = (key: string) => key;

test("a bare /resume searches for a chat to take this chat's tab", () => {
  let searched = 0;
  const native = () => Promise.reject(new Error("a bare /resume names no chat"));
  expect(runResume("  ", native, () => (searched += 1), t)).toBe(true);
  expect(searched).toBe(1);
  expect(resumeSearch("s-1")).toEqual({ id: "agentPane.searchChats", session: "s-1" });
});

test("a page with no chat of its own names none", () => {
  expect(resumeSearch(undefined)).toEqual({ id: "agentPane.searchChats" });
});
