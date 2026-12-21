import { describe, expect, test } from "bun:test";
import { renderToStaticMarkup } from "react-dom/server";
import { AccountUsageCells } from "./components/AccountUsageLine";
import { installCatalog } from "./strings";

// A follow-up report: Settings showed usage numbers with no way to tell when they were read. The
// row says so on hover, and under its bars once the reading is a few minutes old.
installCatalog({ en: { "settingsWindow.models.usage.updated": "Updated %@" } });

const readAt = new Date(2026, 11, 21, 10, 42).getTime();
const usage = {
  readAt,
  windows: [
    { id: "session", usedPercent: 35, resetsAt: readAt / 1000 + 4 * 3600 },
    { id: "weekly", usedPercent: 42, resetsAt: readAt / 1000 + 3 * 86_400 },
  ],
};

describe("AccountUsageCells", () => {
  test("a current reading shows its bars and no time under them", () => {
    const html = renderToStaticMarkup(<AccountUsageCells usage={usage} nowMs={readAt + 30_000} />);
    expect(html).toContain("35%");
    expect(html).toContain("42%");
    expect(html).not.toContain("models-usage-updated");
  });

  test("an older reading says when it was read", () => {
    const html = renderToStaticMarkup(<AccountUsageCells usage={usage} nowMs={readAt + 2 * 3600_000} />);
    expect(html).toMatch(/class="models-usage-updated">Updated 10:42\sAM</);
    expect(html).toContain('data-old="true"');
  });

  test("a reading from another day names the day", () => {
    const html = renderToStaticMarkup(<AccountUsageCells usage={usage} nowMs={readAt + 26 * 3600_000} />);
    expect(html).toMatch(/Updated Dec 21, 10:42\sAM/);
  });

  test("no reading time, no line", () => {
    const html = renderToStaticMarkup(
      <AccountUsageCells usage={{ windows: usage.windows }} nowMs={readAt + 2 * 3600_000} />,
    );
    expect(html).not.toContain("models-usage-updated");
  });
});
