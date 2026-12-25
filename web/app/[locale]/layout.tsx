import type { Metadata } from "next";
import { NextIntlClientProvider } from "next-intl";
import {
  getMessages,
  getTranslations,
  setRequestLocale,
} from "next-intl/server";
import { notFound } from "next/navigation";
import { routing } from "../../i18n/routing";
import {
  buildAlternates,
  defaultOpenGraphImage,
  openGraphDefaults,
  twitterSummary,
} from "../../i18n/seo";
import { homeSeoCopy } from "../../i18n/audited-seo";
import { Providers } from "./providers";
import { ThemeBootstrapScript } from "./theme-bootstrap-script";
import { darkThemeColor, siteThemeBootstrapScript } from "./theme-colors";
import { sharedClientMessages } from "../../i18n/client-messages";

export async function generateMetadata({
  params,
}: {
  params: Promise<{ locale: string }>;
}): Promise<Metadata> {
  const { locale } = await params;
  const t = await getTranslations({ locale, namespace: "meta" });
  const alternates = buildAlternates(locale, "");
  const { title, description } = homeSeoCopy(locale, t);
  return {
    title,
    description,
    openGraph: {
      ...openGraphDefaults(locale, "website"),
      title,
      description,
      url: alternates.canonical,
    },
    twitter: twitterSummary(locale, title, description),
    alternates,
    metadataBase: new URL("https://cmux.com"),
  };
}

export function generateStaticParams() {
  return routing.locales.map((locale) => ({ locale }));
}

export default async function LocaleLayout({
  children,
  params,
}: {
  children: React.ReactNode;
  params: Promise<{ locale: string }>;
}) {
  const { locale } = await params;

  if (!routing.locales.includes(locale as typeof routing.locales[number])) {
    notFound();
  }

  setRequestLocale(locale);

  const [rawMessages, t, DevPanel] = await Promise.all([
    getMessages(),
    getTranslations({ locale, namespace: "meta" }),
    process.env.NODE_ENV === "development"
      ? import("./components/spacing-control").then((mod) => mod.DevPanel)
      : Promise.resolve(null),
  ]);
  const messages = sharedClientMessages(rawMessages);
  const { description: webSiteDescription } = homeSeoCopy(locale, t);

  const organizationJsonLd = {
    "@context": "https://schema.org",
    "@type": "Organization",
    name: "cmux",
    url: "https://cmux.com",
    logo: "https://cmux.com/logo.png",
    sameAs: [
      "https://github.com/manaflow-ai/cmux",
    ],
  };
  const webSiteJsonLd = {
    "@context": "https://schema.org",
    "@type": "WebSite",
    name: "cmux",
    url: "https://cmux.com",
    description: webSiteDescription,
    publisher: {
      "@type": "Organization",
      name: "cmux",
      url: "https://cmux.com",
      logo: "https://cmux.com/logo.png",
    },
    image: defaultOpenGraphImage.url,
  };
  const organizationJsonLdScript = JSON.stringify(organizationJsonLd).replace(
    /</g,
    "\\u003c",
  );
  const webSiteJsonLdScript = JSON.stringify(webSiteJsonLd).replace(
    /</g,
    "\\u003c",
  );

  return (
    <>
      <meta name="theme-color" content={darkThemeColor} />
      <script type="application/ld+json">{organizationJsonLdScript}</script>
      <script type="application/ld+json">{webSiteJsonLdScript}</script>
      <ThemeBootstrapScript script={siteThemeBootstrapScript} />
      <NextIntlClientProvider messages={messages}>
        <Providers>
          {children}
          {DevPanel ? <DevPanel /> : null}
        </Providers>
      </NextIntlClientProvider>
    </>
  );
}
