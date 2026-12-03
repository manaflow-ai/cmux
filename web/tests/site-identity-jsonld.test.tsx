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
  applicationSameAs,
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
    expect(organization.legalName).toBe("Manaflow, Inc.");
    expect(organization.url).toBe("https://cmux.com");
    expect((organization.logo as Node).url).toBe("https://cmux.com/logo.png");
    expect(typeof organization.description).toBe("string");
    expect(
      (organization.founders as Node[]).map((founder) => founder.name),
    ).toEqual(["Lawrence Chen", "Austin Wang"]);
    expect(organization.sameAs).toEqual(organizationSameAs);
  });

  test("sameAs lists each verified profile once, over https", async () => {
    const nodes = await serverJsonLd();
    const organization = byType(nodes, "Organization");
    const application = byType(nodes, "SoftwareApplication");

    expectProfileUrls(organization.sameAs as string[]);
    expectProfileUrls(application.sameAs as string[]);
    for (const url of applicationSameAs) {
      expect(organization.sameAs as string[]).toContain(url);
    }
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

  test("a closing script tag in the data cannot end the script early", async () => {
    const { serializeJsonLd } = await import("../app/lib/site-identity");
    const serialized = serializeJsonLd({ name: "</script><script>x" });

    expect(serialized).not.toContain("</script>");
    expect(JSON.parse(serialized)).toEqual({ name: "</script><script>x" });
  });
});
