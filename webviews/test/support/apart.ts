// How much two screenshots of the same drawing differ, for drawings whose edges fall a little otherwise.
import type { Page } from "playwright";

/// What part of the solid pixels of each of two PNGs (base64) has none of its colour within `radius` of its place in the
/// other. A pixel is solid when a part of its colour is `solid` or more from the ground, which the first pixel has.
export const apart = (page: Page, pictures: string[], { radius, solid }: { radius: number; solid: number }) =>
  page.evaluate(
    async ([pictures, radius, solid]) => {
      const [one, other] = await Promise.all(
        pictures.map(async (picture) => {
          const image = await createImageBitmap(await (await fetch(`data:image/png;base64,${picture}`)).blob());
          const pen = new OffscreenCanvas(image.width, image.height).getContext("2d")!;
          pen.drawImage(image, 0, 0);
          return pen.getImageData(0, 0, image.width, image.height);
        }),
      );
      const missing = (from: ImageData, to: ImageData) => {
        let all = 0;
        let lone = 0;
        for (let at = 0; at < from.data.length; at += 4) {
          const color = from.data.subarray(at, at + 3);
          if (Math.max(...color.map((part, n) => Math.abs(part - from.data[n]!))) < solid) continue;
          all += 1;
          const x = (at / 4) % from.width;
          const y = Math.floor(at / 4 / from.width);
          let found = false;
          for (let v = Math.max(0, y - radius); !found && v <= Math.min(to.height - 1, y + radius); v += 1)
            for (let u = Math.max(0, x - radius); !found && u <= Math.min(to.width - 1, x + radius); u += 1) {
              const there = (v * to.width + u) * 4;
              found = [0, 1, 2].every((part) => Math.abs(color[part]! - to.data[there + part]!) < 60);
            }
          if (!found) lone += 1;
        }
        return all ? lone / all : 1;
      };
      return Math.max(missing(one!, other!), missing(other!, one!));
    },
    [pictures, radius, solid] as const,
  );
