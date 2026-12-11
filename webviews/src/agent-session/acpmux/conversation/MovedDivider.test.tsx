import { describe, expect, test } from "bun:test";
import { renderToStaticMarkup } from "react-dom/server";
import { MovedDivider } from "./MovedDivider";
import { isCloudMoveTarget, isFailedMove, movedDividerKind, movedFromRecord, movedSeconds } from "./movedDividerModel";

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

  // Leo, 2026-12-09: "we can reuse that display code we had for the in-chat line breakers."
  test("a move to another machine reads Moving while in flight, then how long it took", () => {
    const base = { to: "mac-b", from: "mac-a", fromMode: "machine" } as const;
    const moving = renderToStaticMarkup(<MovedDivider moved={{ ...base, moving: true }} />);
    expect(moving).toContain("Moving to mac-b…");
    expect(moving).toContain('data-state="moving"');
    const landed = renderToStaticMarkup(<MovedDivider moved={{ ...base, landedMs: 14_200 }} />);
    expect(landed).toContain("Handed off to mac-b · 14s");
    expect(landed).toContain('data-state="landed"');
  });

  test("a failed move's line is recognised and short moves round up to a second", () => {
    expect(isFailedMove({ failed: true, moveId: "m1" })).toBe(true);
    expect(isFailedMove({ to: "mac-b" })).toBe(false);
    expect(movedSeconds(120, "en")).toBe("1s");
    expect(movedFromRecord({ to: "mac-b", moveId: "m1" })?.moveId).toBe("m1");
  });
});
