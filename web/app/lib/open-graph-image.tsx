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
const CARD_INSET = 40;
const CARD_RADIUS = 18;

export async function openGraphImageResponse(
  locale: string,
): Promise<Response> {
  if (!routing.locales.includes(locale as Locale)) {
    return new Response(null, { status: 404 });
  }

  return renderOpenGraphImage(locale);
}

async function readBundledFont(filename: string): Promise<ArrayBuffer> {
  const data = await readFile(
    join(process.cwd(), "app", "lib", "open-graph-fonts", filename)
  );
  return data.buffer.slice(
    data.byteOffset,
    data.byteOffset + data.byteLength
  ) as ArrayBuffer;
}

async function renderOpenGraphImage(locale: string) {
  const tagline = openGraphImageTagline(locale);
  const localeFont = openGraphLocaleFonts[locale as Locale];
  const [logoData, geistRegular, geistSemiBold, localeFontData] =
    await Promise.all([
      readFile(join(process.cwd(), "public", "logo.png")),
      readBundledFont(openGraphTaglineFallbackFont),
      readBundledFont("geist-semibold.ttf"),
      localeFont
        ? readBundledFont(localeFont.filename)
        : Promise.resolve(null),
    ]);

  const logoSrc = `data:image/png;base64,${logoData.toString("base64")}`;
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
          {/* HTML-rendered workspace preview */}
          <div
            style={{
              display: "flex",
              flexDirection: "column",
              flex: 1,
              overflow: "hidden",
              position: "relative",
              margin: `${CARD_INSET * S}px ${CARD_INSET * S}px 0`,
              borderRadius: CARD_RADIUS * S,
              border: `${1 * S}px solid #343740`,
              backgroundColor: "#15171d",
              boxShadow: `0 ${20 * S}px ${60 * S}px rgba(0,0,0,0.35)`,
            }}
          >
            <div
              style={{
                height: 58 * S,
                display: "flex",
                alignItems: "center",
                gap: 10 * S,
                padding: `0 ${20 * S}px`,
                borderBottom: `${1 * S}px solid #2c2f38`,
                backgroundColor: "#1d2027",
              }}
            >
              {["#ff6b6b", "#ffd166", "#57d68d"].map((color) => (
                <div
                  key={color}
                  style={{
                    width: 12 * S,
                    height: 12 * S,
                    display: "flex",
                    borderRadius: 999,
                    backgroundColor: color,
                  }}
                />
              ))}
              <div
                style={{
                  display: "flex",
                  marginLeft: 18 * S,
                  color: "#8d94a5",
                  fontSize: 18 * S,
                }}
              >
                cmux workspace
              </div>
            </div>
            <div
              style={{
                display: "flex",
                flex: 1,
                padding: 22 * S,
                gap: 22 * S,
              }}
            >
              <div
                style={{
                  width: 185 * S,
                  display: "flex",
                  flexDirection: "column",
                  gap: 14 * S,
                  padding: 16 * S,
                  borderRadius: 12 * S,
                  backgroundColor: "#1d2028",
                }}
              >
                <div style={{ display: "flex", color: "#f2f4f8", fontSize: 20 * S, fontWeight: 600 }}>
                  Workspaces
                </div>
                {["Launch plan", "cmux.com", "Research"].map((name, index) => (
                  <div
                    key={name}
                    style={{
                      display: "flex",
                      padding: `${10 * S}px ${12 * S}px`,
                      borderRadius: 8 * S,
                      color: index === 0 ? "#f3f5ff" : "#8d94a5",
                      backgroundColor: index === 0 ? "#303a67" : "transparent",
                      fontSize: 17 * S,
                    }}
                  >
                    {name}
                  </div>
                ))}
              </div>
              <div
                style={{
                  flex: 1,
                  display: "flex",
                  flexDirection: "column",
                  gap: 18 * S,
                }}
              >
                <div
                  style={{
                    display: "flex",
                    flex: 1,
                    flexDirection: "column",
                    padding: 20 * S,
                    borderRadius: 12 * S,
                    backgroundColor: "#0d0f13",
                    border: `${1 * S}px solid #2b303a`,
                    fontFamily: "monospace",
                    fontSize: 18 * S,
                    lineHeight: 1.55,
                    color: "#b4f6d0",
                  }}
                >
                  <div style={{ display: "flex", color: "#7d86a1" }}>~/cmux.com</div>
                  <div style={{ display: "flex" }}>$ git status --short</div>
                  <div style={{ display: "flex", color: "#8ad9ff" }}>Ready to build together.</div>
                  <div style={{ display: "flex", color: "#7d86a1" }}>$ _</div>
                </div>
                <div style={{ display: "flex", gap: 18 * S, height: 92 * S }}>
                  {["Terminal", "Browser", "Tasks"].map((label, index) => (
                    <div
                      key={label}
                      style={{
                        flex: 1,
                        display: "flex",
                        alignItems: "center",
                        padding: `0 ${18 * S}px`,
                        borderRadius: 10 * S,
                        color: index === 0 ? "#d9ddff" : "#a4abba",
                        backgroundColor: index === 0 ? "#283052" : "#20242c",
                        fontSize: 19 * S,
                      }}
                    >
                      {label}
                    </div>
                  ))}
                </div>
              </div>
            </div>
            <div
              style={{
                position: "absolute",
                bottom: 0,
                left: 0,
                right: 0,
                height: 150 * S,
                background:
                  "linear-gradient(to bottom, rgba(10,10,10,0), rgba(10,10,10,0.8))",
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
