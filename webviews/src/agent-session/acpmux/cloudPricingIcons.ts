// Exact cmuxIcons.json subset used by CloudPricingCards (keeps the 438 kB pack out of cloud-pricing).
// Verified verbatim against cmuxIcons.json in test/lightweight-pages-icons-subset.test.tsx.
import type { SubsetIconCatalog } from "./icons/SubsetIcon";

export const CLOUD_PRICING_ICONS = {
  "action.close": {
    line: [
      {
        d: "M5.25 5.25L18.75 18.75M18.75 5.25L5.25 18.75",
        op: "stroke",
        w: 1.5,
      },
    ],
    solid: [
      {
        d: "M5.25 5.25L18.75 18.75M18.75 5.25L5.25 18.75",
        op: "stroke",
        w: 2.0,
      },
    ],
  },
  "status.check": {
    line: [
      {
        d: "M5.25 12.27L9.84 16.86L18.75 7.14",
        op: "stroke",
        w: 1.5,
      },
    ],
    solid: [
      {
        d: "M5.25 12.27L9.84 16.86L18.75 7.14",
        op: "stroke",
        w: 1.85,
      },
    ],
  },
  "status.error": {
    line: [
      {
        d: "M19.375 12C19.375 16.073 16.073 19.375 12 19.375C7.927 19.375 4.625 16.073 4.625 12C4.625 7.927 7.927 4.625 12 4.625C16.073 4.625 19.375 7.927 19.375 12Z",
        op: "stroke",
        w: 1.5,
      },
      {
        d: "M9.614 9.614L14.386 14.386M14.386 9.614L9.614 14.386",
        op: "stroke",
        w: 1.5,
      },
    ],
    solid: [
      {
        d: "M19.375 12C19.375 16.073 16.073 19.375 12 19.375C7.927 19.375 4.625 16.073 4.625 12C4.625 7.927 7.927 4.625 12 4.625C16.073 4.625 19.375 7.927 19.375 12Z",
        op: "fill",
      },
      {
        d: "M19.375 12C19.375 16.073 16.073 19.375 12 19.375C7.927 19.375 4.625 16.073 4.625 12C4.625 7.927 7.927 4.625 12 4.625C16.073 4.625 19.375 7.927 19.375 12Z",
        op: "stroke",
        w: 1.5,
      },
      {
        d: "M9.614 9.614L14.386 14.386M14.386 9.614L9.614 14.386",
        op: "clearStroke",
        w: 1.75,
      },
    ],
  },
  "time.waiting": {
    line: [
      {
        d: "M20.25 12C20.25 16.556 16.556 20.25 12 20.25C7.444 20.25 3.75 16.556 3.75 12C3.75 7.444 7.444 3.75 12 3.75C16.556 3.75 20.25 7.444 20.25 12Z",
        op: "stroke",
        w: 1.5,
      },
      {
        d: "M12 7.5L12 12.3L15 14.25",
        op: "stroke",
        w: 1.5,
      },
    ],
    solid: [
      {
        d: "M20.25 12C20.25 16.556 16.556 20.25 12 20.25C7.444 20.25 3.75 16.556 3.75 12C3.75 7.444 7.444 3.75 12 3.75C16.556 3.75 20.25 7.444 20.25 12Z",
        op: "stroke",
        w: 2.0,
      },
      {
        d: "M12 7.5L12 12.3L15 14.25",
        op: "stroke",
        w: 2.0,
      },
    ],
  },
} as const satisfies SubsetIconCatalog;
