import { expect, test } from "bun:test";
import { GALLERY_NOW, installGalleryClock } from "../src/gallery/clock";

test("the gallery clock preserves the callable and constructible Date API", () => {
  const RealDate = Date;
  try {
    installGalleryClock();
    const before = Date.now();
    expect(before).toBeGreaterThanOrEqual(GALLERY_NOW);
    const called = Date();
    const calledWithArgument = Reflect.apply(Date, undefined, [0]);
    const constructed = new Date();
    const after = Date.now();

    // Date() returns a local-time string with whole-second precision and ignores arguments.
    for (const value of [called, calledWithArgument]) {
      expect(typeof value).toBe("string");
      expect(RealDate.parse(value)).toBeGreaterThanOrEqual(Math.floor(before / 1000) * 1000);
      expect(RealDate.parse(value)).toBeLessThanOrEqual(after);
    }
    expect(constructed.getTime()).toBeGreaterThanOrEqual(before);
    expect(constructed.getTime()).toBeLessThanOrEqual(after);
    expect(constructed instanceof Date).toBe(true);
    expect(constructed instanceof RealDate).toBe(true);

    expect(new Date(0).getTime()).toBe(0);
    expect(new Date("2020-01-01T00:00:00Z").getTime()).toBe(RealDate.parse("2020-01-01T00:00:00Z"));
    expect(new Date(2020, 4, 6, 7, 8, 9).getTime()).toBe(new RealDate(2020, 4, 6, 7, 8, 9).getTime());
    expect(Number.isNaN(new Date("invalid").getTime())).toBe(true);
    expect(Date.parse).toBe(RealDate.parse);
    expect(Date.UTC).toBe(RealDate.UTC);

    class SceneDate extends Date {}
    const subclass = new SceneDate();
    expect(subclass instanceof SceneDate).toBe(true);
    expect(subclass instanceof RealDate).toBe(true);
    expect(subclass.getTime()).toBeGreaterThanOrEqual(GALLERY_NOW);
  } finally {
    globalThis.Date = RealDate;
  }
});
