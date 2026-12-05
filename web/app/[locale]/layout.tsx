import type { Metadata } from "next";
import { NextIntlClientProvider } from "next-intl";
import {
  getMessages,
  getTranslations,
  setRequestLocale,
} from "next-intl/server";
import { notFound } from "next/navigation";
import { routing } from "../../i18n/routing";
import { prerenderLocales } from "../../i18n/prerender";
import {
  buildAlternates,
  openGraphDefaults,
  twitterSummary,
} from "../../i18n/seo";
import { homeSeoCopy } from "../../i18n/audited-seo";
import { Providers } from "./providers";
import { DevPanel } from "./components/spacing-control";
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
  return prerenderLocales().map((locale) => ({ locale }));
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

  const messages = sharedClientMessages(await getMessages());
  return (
    <>
      <meta name="theme-color" content={darkThemeColor} />
      <ThemeBootstrapScript script={siteThemeBootstrapScript} />
      <NextIntlClientProvider messages={messages}>
        <Providers>
          {children}
          <DevPanel />
        </Providers>
      </NextIntlClientProvider>
    </>
  );
}
