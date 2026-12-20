import { describe, expect, test } from "bun:test";
import { railShowMenuItems, type RailShow } from "./railShow";

const offered = (...items: RailShow[]) => new Set<RailShow>(items);

describe("railShowMenuItems", () => {
  test("normal chat with no incoming agent messages and only subagents stays compact", () => {
    expect(
      railShowMenuItems("prompts", offered("prompts", "mine", "replies", "everything", "subagents")),
    ).toEqual([
      { show: "prompts", checked: true, disabled: false, separatorBefore: false },
      { show: "replies", checked: false, disabled: false, separatorBefore: true },
      { show: "everything", checked: false, disabled: false, separatorBefore: false },
      { show: "subagents", checked: false, disabled: false, separatorBefore: true },
    ]);
  });

  test("chat with incoming agent messages includes My Prompts and From Other Agents", () => {
    expect(
      railShowMenuItems("prompts", offered("prompts", "mine", "received", "replies", "everything")),
    ).toEqual([
      { show: "prompts", checked: true, disabled: false, separatorBefore: false },
      { show: "mine", checked: false, disabled: false, separatorBefore: false },
      { show: "received", checked: false, disabled: false, separatorBefore: false },
      { show: "replies", checked: false, disabled: false, separatorBefore: true },
      { show: "everything", checked: false, disabled: false, separatorBefore: false },
    ]);
  });

  test("active unavailable filter stays visible and checked so the user can switch back", () => {
    expect(railShowMenuItems("errors", offered("prompts", "mine", "replies", "everything"))).toEqual([
      { show: "prompts", checked: false, disabled: false, separatorBefore: false },
      { show: "replies", checked: false, disabled: false, separatorBefore: true },
      { show: "everything", checked: false, disabled: false, separatorBefore: false },
      { show: "errors", checked: true, disabled: true, separatorBefore: true },
    ]);
  });

  test("active mine stays visible and checked even without incoming agent messages", () => {
    expect(railShowMenuItems("mine", offered("prompts", "mine", "replies", "everything"))).toEqual([
      { show: "prompts", checked: false, disabled: false, separatorBefore: false },
      { show: "mine", checked: true, disabled: false, separatorBefore: false },
      { show: "replies", checked: false, disabled: false, separatorBefore: true },
      { show: "everything", checked: false, disabled: false, separatorBefore: false },
    ]);
  });

  test("smart dividers skip empty groups without doubling separators", () => {
    expect(railShowMenuItems("prompts", offered("prompts", "mine", "errors"))).toEqual([
      { show: "prompts", checked: true, disabled: false, separatorBefore: false },
      { show: "errors", checked: false, disabled: false, separatorBefore: true },
    ]);
    expect(railShowMenuItems("prompts", offered("prompts", "mine"))).toEqual([
      { show: "prompts", checked: true, disabled: false, separatorBefore: false },
    ]);
  });
});
