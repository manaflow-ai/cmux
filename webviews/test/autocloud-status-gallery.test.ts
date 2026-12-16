// Exercise the entries the gallery actually loads. A capture with a valid name can still
// silently show the wrong design, fall back to the first fixture, or omit the popover.
import { expect, test } from "bun:test";
import capture from "../scripts/gallery/autocloud-status.capture.json";
import gallery from "../src/sidebar/AutoCloudStatus.gallery";
import matrix from "../src/sidebar/AutoCloudStatusMatrix.gallery";
import fixtures from "../src/sidebar/autocloudStatus.fixtures.json";
import { AUTO_CLOUD_MATRIX_DESIGNS, AUTO_CLOUD_MATRIX_STATES } from "../src/sidebar/autocloudStatusMatrix";

test("each AutoCloud design exposes every matrix state with a unique fixture", () => {
  expect(AUTO_CLOUD_MATRIX_STATES).toEqual([
    "off",
    "synced",
    "syncing",
    "offline",
    "warming",
    "active",
    "here",
    "crowd",
  ]);
  expect(AUTO_CLOUD_MATRIX_DESIGNS).toEqual(["glyph", "pill", "split", "strip"]);
  const ids = fixtures.map(({ id }) => id);
  expect(new Set(ids).size).toBe(ids.length);
  for (const state of AUTO_CLOUD_MATRIX_STATES) {
    expect(ids).toContain(state);
    for (const design of AUTO_CLOUD_MATRIX_DESIGNS) {
      expect(gallery.variants[`${design}-${state}`]?.props).toEqual({ design, state });
    }
  }
  for (const { props } of Object.values(gallery.variants)) expect(ids).toContain(props.state);
});

test("AutoCloud shots cover both matrices and open each design's popover and Spaces variant", () => {
  const names = capture.shots.map(({ name }) => name);
  expect(new Set(names).size).toBe(names.length);
  const variants = (entry: string) => capture.shots.filter((shot) => shot.entry === entry).map((shot) => shot.variant);
  for (const shot of capture.shots) {
    const entry = [gallery, matrix].find(({ id }) => id === shot.entry);
    expect(entry).toBeDefined();
    expect(entry?.variants[shot.variant]).toBeDefined();
  }
  expect(variants(matrix.id).sort()).toEqual(["spaces-off", "spaces-on"]);
  expect(matrix.variants["spaces-off"].props.spaces ?? false).toBe(false);
  expect(matrix.variants["spaces-on"].props.spaces).toBe(true);

  const shots = variants(gallery.id);
  for (const design of AUTO_CLOUD_MATRIX_DESIGNS) {
    const popover = `${design}-popover`;
    const spaces = `${design}-spaces`;
    expect(shots).toContain(popover);
    expect(shots).toContain(spaces);
    expect(gallery.variants[popover]?.props).toMatchObject({ design, open: true });
    expect(gallery.variants[spaces]?.props).toMatchObject({ design, spaces: true });
  }
});
