import { expect, test } from "bun:test";
import { renderToStaticMarkup } from "react-dom/server";
import { sitemapEntries as sitemap } from "../app/sitemap";
import CompanyInformationPage, {
  metadata,
} from "../app/[locale]/(legal)/company-information/page";
import { agentReadablePages } from "../app/lib/agent-page-paths";
import { organizationJsonLd } from "../app/lib/site-identity";

test("publishes the legal entity, contact, address, and both domains", () => {
  const html = renderToStaticMarkup(<CompanyInformationPage />);

  expect(html).toContain("Manaflow, Inc.");
  expect(html).toContain("18428 Vantage Pointe Dr");
  expect(html).toContain("Rowland Heights");
  expect(html).toContain("91748-5142");
  expect(html).toContain("founders@cmux.com");
  expect(html).toContain("manaflow.com");
  expect(html).toContain("cmux.com");
});

test("the site-wide Organization JSON-LD carries the same legal entity", () => {
  const organization = organizationJsonLd();

  expect(organization.parentOrganization.legalName).toBe("Manaflow, Inc.");
  expect(organization.email).toBe("founders@cmux.com");
  expect(organization.address.streetAddress).toBe("18428 Vantage Pointe Dr");
  expect(organization.address.postalCode).toBe("91748-5142");
  expect(organization.parentOrganization.url).toBe("https://manaflow.com");
});

test("keeps the direct page out of discovery indexes", () => {
  const urls = sitemap()
    .map((entry) => entry.url)
    .filter((url) => url.endsWith("/company-information"));

  expect(urls).toEqual([]);
  expect(
    agentReadablePages.some((page) => page.path === "/company-information"),
  ).toBe(false);
  expect(metadata.robots).toEqual({ index: false, follow: false });
});
