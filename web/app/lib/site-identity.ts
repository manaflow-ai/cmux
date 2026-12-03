/**
 * The one source of truth for who publishes cmux.com: the organization, its
 * founders, the macOS app, and every official profile URL.
 *
 * The root layout renders `siteIdentityJsonLd(site)` on every page, and the footer
 * and community links read their URLs from `officialProfiles`. Add a profile
 * here only after checking that the page loads, names cmux or Manaflow, and
 * belongs to us (it links back to cmux.com, our GitHub, or a founder runs it).
 */

export const SITE_URL = "https://cmux.com";
export const ORGANIZATION_ID = `${SITE_URL}/#organization`;
export const SOFTWARE_APPLICATION_ID = `${SITE_URL}/#app`;
export const WEBSITE_ID = `${SITE_URL}/#website`;

/** Profiles linked in the site's own UI (footer, Community page). */
export const officialProfiles = {
  x: "https://x.com/cmux",
  github: "https://github.com/manaflow-ai/cmux",
  githubOrganization: "https://github.com/manaflow-ai",
  discord: "https://discord.gg/xsgFEVrWCZ",
  youtube: "https://www.youtube.com/channel/UCAa89_j-TWkrXfk9A3CbASw",
  linkedin: "https://www.linkedin.com/company/cmux-ai",
} as const;

/**
 * The Organization's sameAs: only profiles we own or records that are
 * canonical for cmux itself (Lawrence, 2026-12-03). Third-party directory
 * listings (AlternativeTo, SaaSHub, F6S) are left out: they are not ours and
 * can tie the entity to pages we do not control. Each was checked on
 * 2026-12-02: the page loads, names cmux, and links back or a founder runs it.
 */
const organizationProfiles = [
  officialProfiles.x,
  officialProfiles.githubOrganization,
  officialProfiles.github,
  officialProfiles.linkedin,
  officialProfiles.youtube,
  officialProfiles.discord,
  "https://www.reddit.com/r/cmux/",
  "https://www.ycombinator.com/companies/cmux",
  "https://www.crunchbase.com/organization/cmux",
] as const;

/** The app's sameAs: its source and the package indexes and launch page for it. */
const applicationProfiles = [
  officialProfiles.github,
  "https://formulae.brew.sh/cask/cmux",
  "https://www.npmjs.com/package/cmux",
  "https://www.producthunt.com/products/cmux",
] as const;

export const organizationSameAs: readonly string[] = organizationProfiles;

export const applicationSameAs: readonly string[] = applicationProfiles;

/** Manaflow, Inc., the company that builds cmux. */
const parentOrganization = {
  "@type": "Organization",
  name: "Manaflow",
  url: "https://manaflow.com",
  sameAs: ["https://www.crunchbase.com/organization/manaflow"],
} as const;

const founder = [
  {
    "@type": "Person",
    name: "Lawrence Chen",
    jobTitle: "Co-founder",
    url: "https://x.com/lawrencecchen",
    sameAs: [
      "https://x.com/lawrencecchen",
      "https://github.com/lawrencecchen",
      "https://www.linkedin.com/in/lawrencecchen/",
    ],
  },
  {
    "@type": "Person",
    name: "Austin Wang",
    jobTitle: "Co-founder",
    url: "https://austinywang.com",
    sameAs: [
      "https://x.com/austinywang",
      "https://github.com/austinywang",
      "https://www.linkedin.com/in/austinwang115/",
    ],
  },
] as const;

export const organizationDescription =
  "cmux builds the open source terminal for coding agents: a native macOS app built on Ghostty with vertical tabs, notifications, split panes, a built-in browser and a socket API.";

export const companyContact = {
  legalName: "Manaflow, Inc.",
  email: "founders@cmux.com",
  streetAddress: "18428 Vantage Pointe Dr",
  addressLocality: "Rowland Heights",
  addressRegion: "CA",
  postalCode: "91748-5142",
  addressCountry: "US",
} as const;

export function organizationJsonLd() {
  return {
    "@type": "Organization",
    "@id": ORGANIZATION_ID,
    name: "cmux",
    legalName: companyContact.legalName,
    url: SITE_URL,
    logo: {
      "@type": "ImageObject",
      url: `${SITE_URL}/logo.png`,
      width: 256,
      height: 256,
    },
    description: organizationDescription,
    email: companyContact.email,
    address: {
      "@type": "PostalAddress",
      streetAddress: companyContact.streetAddress,
      addressLocality: companyContact.addressLocality,
      addressRegion: companyContact.addressRegion,
      postalCode: companyContact.postalCode,
      addressCountry: companyContact.addressCountry,
    },
    founder,
    parentOrganization,
    sameAs: organizationSameAs,
  };
}

export function softwareApplicationJsonLd() {
  return {
    "@type": "SoftwareApplication",
    "@id": SOFTWARE_APPLICATION_ID,
    name: "cmux",
    url: SITE_URL,
    description:
      "Free and open source native macOS terminal built on Ghostty for running coding agents such as Claude Code, Codex, OpenCode and Gemini CLI side by side.",
    applicationCategory: "DeveloperApplication",
    operatingSystem: "macOS 14.0 or later",
    downloadUrl: `${SITE_URL}/download`,
    image: `${SITE_URL}/logo.png`,
    license: "https://github.com/manaflow-ai/cmux/blob/main/LICENSE",
    isAccessibleForFree: true,
    offers: {
      "@type": "Offer",
      price: "0",
      priceCurrency: "USD",
    },
    author: { "@id": ORGANIZATION_ID },
    publisher: { "@id": ORGANIZATION_ID },
    sameAs: applicationSameAs,
  };
}

/** The WebSite, published by the Organization. DESCRIPTION is the page locale's home description. */
export function webSiteJsonLd(site: { description: string; image: string }) {
  return {
    "@type": "WebSite",
    "@id": WEBSITE_ID,
    name: "cmux",
    url: SITE_URL,
    description: site.description,
    image: site.image,
    publisher: { "@id": ORGANIZATION_ID },
  };
}

/**
 * The site-wide graph the root layout puts in every page's <head>: one block,
 * so every `@id` reference in it resolves without merging separate scripts.
 */
export function siteIdentityJsonLd(site: { description: string; image: string }) {
  return {
    "@context": "https://schema.org",
    "@graph": [
      organizationJsonLd(),
      webSiteJsonLd(site),
      softwareApplicationJsonLd(),
    ],
  };
}

/** Serialize JSON-LD for an inline <script>, safe inside HTML. */
export function serializeJsonLd(data: unknown): string {
  return JSON.stringify(data).replace(/</g, "\\u003c");
}
