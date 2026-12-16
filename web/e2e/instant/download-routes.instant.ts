import { expect, test } from "@playwright/test";

const appStoreUrl = "https://apps.apple.com/us/app/cmux/id6783338052";
const releases = "https://github.com/manaflow-ai/cmux/releases";
const builds = [
  { arch: "arm64", filename: "cmux-macos-arm64.dmg" },
  { arch: "x86_64", filename: "cmux-macos-x86_64.dmg" },
  { arch: "universal", filename: "cmux-macos.dmg" },
] as const;

test.beforeEach(async ({ page, baseURL }) => {
  // Third-party analytics must not delay hydration or make this route check
  // depend on external services. Individual tests register destination fixtures.
  await page.route("**/*", (route) =>
    new URL(route.request().url()).origin === new URL(baseURL!).origin
      ? route.continue()
      : route.abort(),
  );
});

test("anonymous iOS visitors can use both App Store CTAs", async ({ page }) => {
  // Exercise the real links without contacting the store or requiring a login.
  await page.route(appStoreUrl, (route) => route.fulfill({
    contentType: "text/html",
    body: "<h1>App Store fixture</h1>",
  }));
  for (const placement of ["ios-cta", "ios-cta-bottom"]) {
    const response = await page.goto("/ios");
    expect(response?.status()).toBe(200);
    await expect(page).toHaveURL(/\/ios$/);
    const cta = page.locator(`[data-dev="${placement}"] a[href="${appStoreUrl}"]`);
    await expect(cta).toBeVisible();
    await cta.click();
    await expect(page).toHaveURL(appStoreUrl);
    await expect(page.getByRole("heading", { name: "App Store fixture" })).toBeVisible();
  }
});

for (const edition of ["next", "classic"] as const) {
  for (const { arch, filename } of builds) {
    test(`anonymous ${edition} confirmation downloads ${arch}`, async ({ page }) => {
      // Latest may legitimately still be pre-2.0. The route contract is its
      // normal URL, not the release currently published behind that URL.
      const releasePath = edition === "next" ? "latest/download" : "download/v0.65.2.2";
      const expectedUrl = `${releases}/${releasePath}/${filename}`;
      await page.route(`${releases}/**`, (route) => route.fulfill({
        contentType: "application/octet-stream",
        headers: { "content-disposition": 'attachment; filename="fixture.dmg"' },
        body: "deterministic download fixture",
      }));
      const path = `${edition === "next" ? "/next" : ""}/download/confirmation`;
      const downloadRequest = page.waitForRequest((request) => request.url() === expectedUrl);
      const response = await page.goto(`${path}?dl=1&arch=${arch}`, { waitUntil: "domcontentloaded" });
      expect(response?.status()).toBe(200);
      expect((await downloadRequest).url()).toBe(expectedUrl);
      await expect(page).toHaveURL(new RegExp(`${path}\\?arch=${arch}$`));
      // Retry and alternate-build links must all stay within this edition.
      for (const build of builds) {
        await expect(page.locator(`main a[href="${releases}/${releasePath}/${build.filename}"]`)).toBeVisible();
      }
    });
  }
}
