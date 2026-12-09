import { describe, expect, test } from "bun:test";
import { renderToStaticMarkup } from "react-dom/server";
import { MovedDivider } from "./MovedDivider";
import {
  isCloudMoveTarget,
  movedDividerKind,
  movedFromRecord,
  restartPauseFromRecord,
  restartPauseKind,
  restartPauseSeconds,
} from "./movedDividerModel";

describe("movedFromRecord", () => {
  test("parses a Cloud handoff record from acpmux", () => {
    const moved = movedFromRecord({
      text: "Moved to Cloud · Mac went to sleep",
      to: "Cloud",
      from: "cosmic-gray",
      why: "Mac went to sleep",
      machine: "vm-123",
      undo: { machine: "cosmic-gray", mode: "auto" },
    });
    expect(moved).toEqual({
      to: "Cloud",
      from: "cosmic-gray",
      machine: "vm-123",
      why: "Mac went to sleep",
      fromMode: "auto",
    });
    expect(isCloudMoveTarget(moved!)).toBe(true);
    expect(movedDividerKind(moved!)).toBe("toCloud");
  });

  test("parses a return from Cloud to a local machine", () => {
    const moved = movedFromRecord({
      to: "cosmic-gray",
      from: "cmux-vm-123",
      undo: { machine: "cmux-vm-123", mode: "cloud" },
    });
    expect(moved).toEqual({
      to: "cosmic-gray",
      from: "cmux-vm-123",
      fromMode: "cloud",
    });
    expect(isCloudMoveTarget(moved!)).toBe(false);
    expect(movedDividerKind(moved!)).toBe("returned");
  });

  test("parses a machine-to-machine move and respects localMachineName", () => {
    const moved = movedFromRecord({
      to: "ovh-1",
      from: "cosmic-gray",
      undo: { machine: "cosmic-gray", mode: { machine: "cosmic-gray" } },
    });
    expect(moved).toEqual({
      to: "ovh-1",
      from: "cosmic-gray",
      fromMode: "machine",
    });
    expect(movedDividerKind(moved!, "cosmic-gray")).toBe("toMachine");
    expect(movedDividerKind(moved!, "OVH-1")).toBe("returned");
  });

  test("ignores records without a non-empty target", () => {
    expect(movedFromRecord({})).toBeUndefined();
    expect(movedFromRecord({ to: "   " })).toBeUndefined();
  });
});

describe("MovedDivider", () => {
  test("renders a Cloud handoff divider with cloud icon and reason tooltip", () => {
    const html = renderToStaticMarkup(
      <MovedDivider
        moved={{
          to: "Cloud",
          from: "cosmic-gray",
          machine: "vm-123",
          why: "Mac went to sleep",
          fromMode: "auto",
        }}
      />,
    );
    expect(html).toContain('class="cv-moved"');
    expect(html).toContain('data-kind="toCloud"');
    expect(html).not.toContain("title=");
    expect(html).toContain("Handed off to cloud");
    expect(html).toContain('data-icon="cloud"');
    expect(html).not.toContain('<path d="M4.6');
  });

  test("renders a return divider with devices icon", () => {
    const html = renderToStaticMarkup(
      <MovedDivider
        moved={{
          to: "cosmic-gray",
          from: "cmux-vm-123",
          fromMode: "cloud",
        }}
      />,
    );
    expect(html).toContain('data-kind="returned"');
    expect(html).toContain("Returned to cosmic-gray");
    expect(html).toContain('data-icon="machine.remote"');
  });

  test("renders a peer machine handoff divider with devices icon", () => {
    const html = renderToStaticMarkup(
      <MovedDivider
        moved={{
          to: "ovh-1",
          from: "cosmic-gray",
          fromMode: "machine",
        }}
      />,
    );
    expect(html).toContain('data-kind="toMachine"');
    expect(html).toContain("Handed off to ovh-1");
    expect(html).toContain('data-icon="machine.remote"');
  });
});

describe("restart pause (update_turns.rs pause_line)", () => {
  test("parses acpmux's pause record as an update with its gap", () => {
    const pause = restartPauseFromRecord({ text: "Updated cmux · 3 s", cause: "update", gapMs: 3400 });
    expect(pause).toEqual({ cause: "update", gapMs: 3400 });
    expect(restartPauseSeconds({ cause: "update", gapMs: 1001 })).toBe(1);
    expect(restartPauseKind(pause!)).toBe("updated");
    expect(restartPauseSeconds(pause!)).toBe(3);
  });

  test("a restart of the same build reads as restarted, never under 1 s", () => {
    const pause = restartPauseFromRecord({ cause: "restart", gapMs: 120 });
    expect(restartPauseKind(pause!)).toBe("restarted");
    expect(restartPauseSeconds(pause!)).toBe(1);
  });

  test("ignores a record with no usable gap", () => {
    expect(restartPauseFromRecord({})).toBeUndefined();
    expect(restartPauseFromRecord({ gapMs: 0 })).toBeUndefined();
    expect(restartPauseFromRecord({ gapMs: "3000" })).toBeUndefined();
  });

  test("draws the move's divider, not a new one, with the update label", () => {
    const html = renderToStaticMarkup(<MovedDivider pause={{ cause: "update", gapMs: 3000 }} />);
    expect(html).toContain('class="cv-moved"');
    expect(html).toContain('data-kind="updated"');
    expect(html).toContain('role="separator"');
    expect(html).toContain("Updated cmux · 3 s");
  });

  test("draws nothing with neither a move nor a pause", () => {
    expect(renderToStaticMarkup(<MovedDivider />)).toBe("");
  });
});
