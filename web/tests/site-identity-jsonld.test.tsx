import { describe, expect, mock, test } from "bun:test";
import { renderToStaticMarkup } from "react-dom/server";

mock.module("next/font/google", () => ({
  Geist: () => ({ variable: "font-geist-sans" }),
  Geist_Mono: () => ({ variable: "font-geist-mono" }),
}));
mock.module("next/headers", () => ({
  headers: async () => new Headers({ "x-next-intl-locale": "en" }),
}));
mock.module("next-intl/server", () => ({
  getTranslations: async () => (key: string) => key,
}));

const { default: RootLayout } = await import("../app/layout");
const {
  ORGANIZATION_ID,
  SOFTWARE_APPLICATION_ID,
  officialProfiles,
  organizationSameAs,
} = await import("../app/lib/site-identity");

type Node = Record<string, unknown>;

/** Render the root layout the way the server sends it and parse its JSON-LD. */
async function serverJsonLd(): Promise<Node[]> {
  const tree = await RootLayout({ children: <main>page</main> });
  const html = renderToStaticMarkup(tree);
  const scripts = [
    ...html.matchAll(
      /<script type="application\/ld\+json">([\s\S]*?)<\/script>/g,
    ),
  ].map((match) => match[1]);
  expect(scripts.length).toBeGreaterThan(0);
  return scripts.flatMap((source) => {
    const data = JSON.parse(source) as Node;
    expect(data["@context"]).toBe("https://schema.org");
    return (data["@graph"] as Node[] | undefined) ?? [data];
  });
}

function byType(nodes: Node[], type: string): Node {
  const matches = nodes.filter((node) => node["@type"] === type);
  expect(matches).toHaveLength(1);
  return matches[0];
}

function expectProfileUrls(urls: readonly string[]) {
  expect(urls.length).toBeGreaterThan(0);
  expect(new Set(urls).size).toBe(urls.length);
  for (const url of urls) {
    expect(new URL(url).protocol).toBe("https:");
  }
}

describe("site identity JSON-LD", () => {
  test("the server HTML of every page carries the Organization", async () => {
    const organization = byType(await serverJsonLd(), "Organization");

    expect(organization["@id"]).toBe(ORGANIZATION_ID);
    expect(organization.name).toBe("cmux");
    // The legal entity is the parent, Manaflow, Inc.; cmux is its product, not a second name for it.
    expect(organization.legalName).toBeUndefined();
    expect(organization.url).toBe("https://cmux.com");
    expect((organization.logo as Node).url).toBe("https://cmux.com/logo.png");
    expect(typeof organization.description).toBe("string");
    expect(
      (organization.founder as Node[]).map((founder) => founder.name),
    ).toEqual(["Lawrence Chen", "Austin Wang"]);
    expect(organization.sameAs).toEqual(organizationSameAs);
  });

  test("sameAs lists each verified profile once, over https", async () => {
    const nodes = await serverJsonLd();
    const organization = byType(nodes, "Organization");
    const application = byType(nodes, "SoftwareApplication");

    expectProfileUrls(organization.sameAs as string[]);
    expectProfileUrls(application.sameAs as string[]);
    for (const url of Object.values(officialProfiles)) {
      expect(organization.sameAs as string[]).toContain(url);
    }
  });

  test("the macOS app links back to the Organization", async () => {
    const application = byType(await serverJsonLd(), "SoftwareApplication");

    expect(application["@id"]).toBe(SOFTWARE_APPLICATION_ID);
    expect(application.operatingSystem).toBe("macOS 14.0 or later");
    expect(application.applicationCategory).toBe("DeveloperApplication");
    expect(application.author).toEqual({ "@id": ORGANIZATION_ID });
    expect(application.publisher).toEqual({ "@id": ORGANIZATION_ID });
    expect((application.offers as Node).price).toBe("0");
  });

  test("the WebSite node is in the Organization's graph, so its publisher reference resolves", async () => {
    const tree = await RootLayout({ children: <main>page</main> });
    const html = renderToStaticMarkup(tree);
    const graphs = [
      ...html.matchAll(
        /<script type="application\/ld\+json">([\s\S]*?)<\/script>/g,
      ),
    ]
      .map((match) => JSON.parse(match[1]) as Node)
      .filter((block) => Array.isArray(block["@graph"]));
    expect(graphs).toHaveLength(1);
    const nodes = graphs[0]["@graph"] as Node[];
    const webSite = byType(nodes, "WebSite");
    const organization = byType(nodes, "Organization");

    expect(webSite["@id"]).toBe("https://cmux.com/#website");
    expect(webSite.url).toBe("https://cmux.com");
    expect(webSite.publisher).toEqual({ "@id": organization["@id"] });
    expect(typeof webSite.description).toBe("string");
    expect((webSite.description as string).length).toBeGreaterThan(0);
  });

  test("sameAs lists only profiles we own or that are canonical for cmux, and Manaflow is the parent", async () => {
    // Lawrence, 2026-12-02: third-party directory listings in sameAs could hurt the entity; keep only our own
    // profiles and canonical records, and model Manaflow as the parent organization.
    const nodes = await serverJsonLd();
    const organization = byType(nodes, "Organization");
    const application = byType(nodes, "SoftwareApplication");

    expect(organization.sameAs).toEqual([
      "https://x.com/cmux",
      "https://github.com/manaflow-ai",
      "https://github.com/manaflow-ai/cmux",
      "https://www.linkedin.com/company/cmux-ai",
      "https://www.youtube.com/channel/UCAa89_j-TWkrXfk9A3CbASw",
      "https://discord.gg/xsgFEVrWCZ",
      "https://www.reddit.com/r/cmux/",
      "https://www.ycombinator.com/companies/cmux",
      "https://www.crunchbase.com/organization/cmux",
    ]);
    expect(application.sameAs).toEqual([
      "https://github.com/manaflow-ai/cmux",
      "https://formulae.brew.sh/cask/cmux",
      "https://www.npmjs.com/package/cmux",
      "https://www.producthunt.com/products/cmux",
    ]);
    // cmux is not another name for Manaflow; Manaflow is its parent.
    expect(organization.alternateName).toBeUndefined();
    expect(organization.parentOrganization).toEqual({
      "@type": "Organization",
      name: "Manaflow",
      legalName: "Manaflow, Inc.",
      url: "https://manaflow.com",
      sameAs: ["https://www.crunchbase.com/organization/manaflow"],
    });
    const everyUrl = JSON.stringify(nodes);
    for (const removed of ["alternativeto.net", "saashub.com", "f6s.com"]) {
      expect(everyUrl).not.toContain(removed);
    }
  });

  test("a closing script tag in the data cannot end the script early", async () => {
    const { serializeJsonLd } = await import("../app/lib/site-identity");
    const serialized = serializeJsonLd({ name: "</script><script>x" });

    expect(serialized).not.toContain("</script>");
    expect(JSON.parse(serialized)).toEqual({ name: "</script><script>x" });
  });
});
