import { expect, test } from "bun:test";
import { heldOptionPick, HELD_FAST_ID } from "../src/agent-session/acpmux/heldOptions";
import type { AcpmuxSnapshot } from "../src/agent-session/acpmux/model";
import { pendingSpeed } from "../src/agent-session/acpmux/pendingSpeed";

// Grok 2.0.15's `fast` session option as its signed-in `session/new` lists it (live 2026-12-13):
// Speed, Standard/Fast as "false"/"true", set with `session/set_config_option` and a string value
// (a boolean is refused: "fast requires a string value"). Only the models that list a Speed switch
// in `_meta.modelOptions` carry it; the daemon marks those `fast` in the catalog (meta_fast.rs).
const grokSpeed = {
  id: "fast",
  name: "Speed",
  type: "select",
  currentValue: "false",
  options: [
    { value: "false", name: "Standard" },
    { value: "true", name: "Fast" },
  ],
};

const newGrokChat = (model: string) =>
  ({
    summary: { sessionId: "", harness: "grok", model },
    catalog: [
      {
        id: "grok",
        name: "Grok",
        models: [
          { id: "claude-opus-5-5", fast: true },
          { id: "composer-2.5", fast: true },
          { id: "claude-haiku-4-5", fast: false },
        ],
      },
    ],
  }) as unknown as AcpmuxSnapshot;

test("a new Grok chat offers Fast for a model that lists Speed, not for one that does not", () => {
  expect(pendingSpeed(newGrokChat("claude-opus-5-5"))?.options.map((o) => o.value)).toEqual(["off", "on"]);
  expect(pendingSpeed(newGrokChat("composer-2.5"))).toBeDefined();
  expect(pendingSpeed(newGrokChat("claude-haiku-4-5"))).toBeUndefined();
});

test("a Fast pick held before the Grok chat opens lands on Grok's own fast option as its string value", () => {
  expect(heldOptionPick(HELD_FAST_ID, "on", [grokSpeed])).toEqual({ configId: "fast", value: "true" });
  expect(heldOptionPick(HELD_FAST_ID, "off", [grokSpeed])).toEqual({ configId: "fast", value: "false" });
  // A model without Speed: Grok's session lists no fast option, so nothing is sent.
  expect(heldOptionPick(HELD_FAST_ID, "on", [])).toBeUndefined();
});
