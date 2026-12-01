import { preferredLocaleFromAcceptLanguage } from "../../i18n/accept-language";
import { routing, type Locale } from "../../i18n/routing";

/**
 * Select the locale for an API response. Native clients may send the
 * middleware locale header; browser requests use the URL/referrer or the
 * standard Accept-Language negotiation.
 */
export function requestLocale(request: Request): Locale {
  const headerLocale = localeFromValue(request.headers.get("x-next-intl-locale"));
  if (headerLocale) return headerLocale;

  const urlLocale = localeFromPath(request.url);
  if (urlLocale) return urlLocale;

  const referer = request.headers.get("referer");
  if (referer) {
    const refererLocale = localeFromPath(referer);
    if (refererLocale) return refererLocale;
  }

  const cookieLocale = localeFromCookie(request.headers.get("cookie"));
  if (cookieLocale) return cookieLocale;

  return preferredLocaleFromAcceptLanguage(request.headers.get("accept-language") ?? "");
}

function localeFromPath(value: string): Locale | null {
  try {
    const firstSegment = new URL(value).pathname.split("/").filter(Boolean)[0];
    return localeFromValue(firstSegment);
  } catch {
    return null;
  }
}

function localeFromCookie(value: string | null): Locale | null {
  if (!value) return null;
  const localeCookie = value
    .split(";")
    .map((part) => part.trim())
    .find((part) => part.startsWith("NEXT_LOCALE="));
  return localeFromValue(localeCookie?.slice("NEXT_LOCALE=".length));
}

function localeFromValue(value: string | null | undefined): Locale | null {
  const normalized = value?.trim().toLowerCase();
  if (!normalized) return null;
  return routing.locales.find((locale) => locale.toLowerCase() === normalized) ?? null;
}
