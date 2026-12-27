import { expect, test } from "bun:test";
import { boundedNativeText } from "../src/agent-session/acpmux/header/nativeRowTools";
import { springLinear } from "../src/apps/scene/motionProps";
import { chatOutputs } from "../src/agent-session/acpmux/session-info/chatOutputs";
import { producedLinks } from "../src/agent-session/acpmux/session-info/producedLinks";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";

test("springLinear retains hot springs in LRU order past 64 distinct entries", () => {
  const first = springLinear({ response: 0.31, dampingFraction: 0.85 });
  for (let i = 1; i < 64; i += 1) {
    springLinear({ response: 0.31 + i * 0.01, dampingFraction: 0.85 });
  }
  // Touch `first` so it becomes most-recently-used before overflowing capacity.
  expect(springLinear({ response: 0.31, dampingFraction: 0.85 })).toBe(first);

  // Inserting a 65th distinct spring evicts the LRU entry, keeping `first` cached by reference.
  springLinear({ response: 2.5, dampingFraction: 0.9 });
  expect(springLinear({ response: 0.31, dampingFraction: 0.85 })).toBe(first);
});

test("chatOutputs and producedLinks preserve active folder/repo folds past 8 distinct contexts", () => {
  const rows: AcpmuxRow[] = [
    {
      id: "a1",
      kind: "assistant",
      text: "Opened https://github.com/manaflow-ai/cmux/pull/42 and wrote `/tmp/repo0/out.md`",
      at: 1,
      version: 1,
    },
  ];
  const firstOut = chatOutputs(rows, "/tmp/repo0");
  const firstLinks = producedLinks(rows, "manaflow-ai/cmux");

  for (let i = 1; i < 8; i += 1) {
    chatOutputs(rows, `/tmp/repo${i}`);
    producedLinks(rows, `org/repo${i}`);
  }
  // Touch repo0 / manaflow-ai/cmux so they become MRU before overflowing 8 entries.
  expect(chatOutputs(rows, "/tmp/repo0")).toBe(firstOut);
  expect(producedLinks(rows, "manaflow-ai/cmux")).toBe(firstLinks);

  // Adding a 9th folder/repo evicts only the LRU fold, keeping active ones cached by reference.
  chatOutputs(rows, "/tmp/repo9");
  producedLinks(rows, "org/repo9");
  expect(chatOutputs(rows, "/tmp/repo0")).toBe(firstOut);
  expect(producedLinks(rows, "manaflow-ai/cmux")).toBe(firstLinks);
});

test("boundedNativeText remains exact across cache capacity rollover (> 2048 distinct inputs)", () => {
  const first = boundedNativeText("label-0");
  expect(first).toBe("label-0");
  for (let i = 1; i <= 2100; i += 1) {
    expect(boundedNativeText(`label-${i}`)).toBe(`label-${i}`);
  }
  expect(boundedNativeText("label-2100")).toBe("label-2100");
  expect(boundedNativeText("   ")).toBe("…");
});
