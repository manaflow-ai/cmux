import { strict as assert } from "node:assert";
import { test } from "node:test";
import { verifiedRolloutHold } from "./cloud-chief-rollout.ts";

test("only a staged host still running the expected image can report a rollout hold", () => {
  const commit = "a".repeat(40);
  const channel = { commit, rollout: { pct: 0, rings: { internal: { pct: 10 } } } };
  const state = {
    first_ready: { channel_commit: commit, outcome: "on_image" },
    look: { outcome: "held", reason: "rollout" },
    last: `staged rollout at 0%: this host's bucket for ${commit} is 7`,
  };
  const held = (status: unknown, ring = "", version = "acpmux 2.0.0 (511ef35b4 2026-12-21)") =>
    verifiedRolloutHold(channel, ring, "2.0.0+511ef35b4c47", version, status);
  assert.ok(held({ state }));
  assert.ok(!held({ state }, "internal"));
  assert.ok(!held({ state }, "", "acpmux 2.0.0 (123456789 2026-12-21)"));
  assert.ok(!held({ state, off: true }));
  assert.ok(!held({ state: { ...state, look: { outcome: "held", reason: "other" } } }));
  assert.ok(!held({ state: { ...state, last: state.last.replace(commit, "b".repeat(40)) } }));
  state.last = state.last.replace("0%", "10%");
  assert.ok(!held({ state }, "internal"));
  state.last = state.last.replace("is 7", "is 10");
  assert.ok(held({ state }, "internal"));
  channel.rollout.pct = 100;
  assert.ok(!held({ state }));
});
