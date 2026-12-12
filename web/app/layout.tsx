import { Geist, Geist_Mono } from "next/font/google";
import { headers } from "next/headers";
import { getTranslations } from "next-intl/server";
import { routing, type Locale } from "../i18n/routing";
import { serializeJsonLd, siteIdentityJsonLd } from "./lib/site-identity";
import { nextEditionLaunched } from "./lib/next-edition";
import { homeSeoCopy } from "../i18n/audited-seo";
import { defaultOpenGraphImage, nextOpenGraphImage } from "../i18n/seo";
import "./globals.css";

const geistSans = Geist({
  variable: "--font-geist-sans",
  subsets: ["latin"],
});

const geistMono = Geist_Mono({
  variable: "--font-geist-mono",
  subsets: ["latin"],
});

const nextIntlLocaleHeader = "x-next-intl-locale";

// The document attributes and RSS metadata depend on the locale injected by
// the request proxy. Deeper route segments can still opt into instant
// navigation validation independently.
export const instant = false;

function localeFromHeader(value: string | null): Locale {
  return routing.locales.includes(value as Locale)
    ? (value as Locale)
    : routing.defaultLocale;
}

function directionForLocale(locale: Locale): "ltr" | "rtl" {
  return locale === "ar" ? "rtl" : "ltr";
}

export default async function RootLayout({
  children,
}: {
  children: React.ReactNode;
}) {
  const locale = localeFromHeader((await headers()).get(nextIntlLocaleHeader));
  const dir = directionForLocale(locale);
  const blogTranslations = await getTranslations({ locale, namespace: "blog" });
  const meta = await getTranslations({ locale, namespace: "meta" });
  const siteIdentity = siteIdentityJsonLd({
    description: homeSeoCopy(locale, meta).description,
    image: nextEditionLaunched ? nextOpenGraphImage().url : defaultOpenGraphImage.url,
  });
  const feedUrl =
    locale === routing.defaultLocale
      ? "https://cmux.com/feed.xml"
      : `https://cmux.com/${locale}/feed.xml`;

  return (
    <html lang={locale} dir={dir} suppressHydrationWarning>
      <head>
        <link
          rel="alternate"
          type="application/rss+xml"
          title={blogTranslations("layoutTitle")}
          href={feedUrl}
        />
        <script
          type="application/ld+json"
          dangerouslySetInnerHTML={{
            __html: serializeJsonLd(siteIdentity),
          }}
        />
      </head>
      <body
        className={`${geistSans.variable} ${geistMono.variable} font-sans antialiased`}
      >
        {children}
      </body>
    </html>
  );
}
