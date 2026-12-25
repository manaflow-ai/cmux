import { ImageResponse } from "next/og";
import { readFile } from "fs/promises";
import { join } from "path";
import {
  openGraphLocaleFonts,
  openGraphTaglineFallbackFont,
} from "@/app/lib/open-graph-font-config";
import { openGraphImageTagline } from "@/i18n/seo";
import { routing, type Locale } from "@/i18n/routing";

const size = { width: 1200, height: 630 };

const S = 2; // render at 2x for sharper images on social platforms
const SCREENSHOT_INSET = 40;
const SCREENSHOT_RADIUS = 18;

export async function openGraphImageResponse(
  locale: string,
): Promise<Response> {
  if (!routing.locales.includes(locale as Locale)) {
    return new Response(null, { status: 404 });
  }

  return renderOpenGraphImage(locale);
}

const fontCache = new Map<string, Promise<ArrayBuffer>>();
const dataUrlCache = new Map<string, Promise<string>>();

function readBundledFont(filename: string): Promise<ArrayBuffer> {
  const filePath = join(process.cwd(), "app", "lib", "open-graph-fonts", filename);
  const cached = fontCache.get(filePath);
  if (cached) return cached;
  const pending = readFile(filePath)
    .then(
      (data) =>
        data.buffer.slice(
          data.byteOffset,
          data.byteOffset + data.byteLength,
        ) as ArrayBuffer,
    )
    .catch((err) => {
      fontCache.delete(filePath);
      throw err;
    });
  fontCache.set(filePath, pending);
  return pending;
}

function readPngDataUrl(filePath: string): Promise<string> {
  const cached = dataUrlCache.get(filePath);
  if (cached) return cached;
  const pending = readFile(filePath)
    .then((data) => `data:image/png;base64,${data.toString("base64")}`)
    .catch((err) => {
      dataUrlCache.delete(filePath);
      throw err;
    });
  dataUrlCache.set(filePath, pending);
  return pending;
}

async function renderOpenGraphImage(locale: string) {
  const tagline = openGraphImageTagline(locale);
  const localeFont = openGraphLocaleFonts[locale as Locale];
  const [logoSrc, screenshotSrc, geistRegular, geistSemiBold, localeFontData] =
    await Promise.all([
      readPngDataUrl(join(process.cwd(), "public", "logo.png")),
      readPngDataUrl(
        join(
          process.cwd(),
          "app",
          "[locale]",
          "(landing)",
          "assets",
          "landing-image.png",
        ),
      ),
      readBundledFont(openGraphTaglineFallbackFont),
      readBundledFont("geist-semibold.ttf"),
      localeFont
        ? readBundledFont(localeFont.filename)
        : Promise.resolve(null),
    ]);
  const fonts = [];
  fonts.push({
    name: "Geist",
    data: geistRegular,
    weight: 400 as const,
    style: "normal" as const,
  });
  fonts.push({
    name: "Geist",
    data: geistSemiBold,
    weight: 600 as const,
    style: "normal" as const,
  });
  if (localeFont && localeFontData) {
    fonts.push({
      name: localeFont.name,
      data: localeFontData,
      weight: 400 as const,
      style: "normal" as const,
    });
  }
  const taglineFontFamily = localeFont ? `${localeFont.name}, Geist` : "Geist";
  const taglineDirection = locale === "ar" ? "rtl" : "ltr";

  return new ImageResponse(
    (
      <div
        style={{
          width: "100%",
          height: "100%",
          display: "flex",
          flexDirection: "column",
          backgroundColor: "#0a0a0a",
          fontFamily: "Geist",
          paddingBottom: 28 * S,
        }}
      >
        <div
          style={{
            display: "flex",
            flexDirection: "column",
            flex: 1,
          }}
        >
          {/* Screenshot */}
          <div
            style={{
              display: "flex",
              flex: 1,
              overflow: "hidden",
              position: "relative",
              margin: `${SCREENSHOT_INSET * S}px ${SCREENSHOT_INSET * S}px 0`,
              borderRadius: SCREENSHOT_RADIUS * S,
            }}
          >
            <img
              src={screenshotSrc}
              width={(size.width - SCREENSHOT_INSET * 2) * S}
              alt=""
            />
            <div
              style={{
                position: "absolute",
                bottom: 0,
                left: 0,
                right: 0,
                height: 320 * S,
                background:
                  "linear-gradient(to bottom, rgba(10,10,10,0), rgba(10,10,10,1))",
              }}
            />
          </div>

          {/* Branding bar */}
          <div
            style={{
              display: "flex",
              alignItems: "center",
              marginTop: -60 * S,
              paddingLeft: 25 * S,
            }}
          >
            <div
              style={{
                display: "flex",
                alignItems: "center",
                gap: 20 * S,
              }}
            >
              <img
                src={logoSrc}
                width={112 * S}
                height={112 * S}
                alt=""
                style={{ borderRadius: 20 * S }}
              />
              <div style={{ display: "flex", flexDirection: "column" }}>
                <div
                  style={{
                    fontSize: 48 * S,
                    fontWeight: 600,
                    color: "#ededed",
                    letterSpacing: "-0.02em",
                    lineHeight: 1,
                    marginTop: -8 * S,
                  }}
                >
                  cmux
                </div>
                <div
                  style={{
                    fontSize: 34 * S,
                    fontFamily: taglineFontFamily,
                    direction: taglineDirection,
                    fontWeight: 400,
                    color: "#cfcfcf",
                    marginTop: 5 * S,
                    lineHeight: 1,
                  }}
                >
                  {tagline}
                </div>
              </div>
            </div>
          </div>
        </div>
      </div>
    ),
    {
      width: size.width * S,
      height: size.height * S,
      headers: {
        "Cache-Control": "public, max-age=0, s-maxage=31536000, immutable",
      },
      ...(fonts.length > 0 ? { fonts } : {}),
    }
  );
}
