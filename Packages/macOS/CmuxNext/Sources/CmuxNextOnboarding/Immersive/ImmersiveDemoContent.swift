import CmuxNextCompat
import CmuxNextDesign
import CmuxNextSettings
import Foundation

/// Static HTML previews, demo shell scripts, and non-blocking temp-script file helpers for
/// immersive onboarding (lives in `CmuxNextOnboarding` with zero `CmuxNextApp` coupling).
enum ImmersiveDemoContent {
    static let demoNames: Set<String> = [
        "~", "webapp", "dark-mode", "dashboard", "webapp-showcase",
        "New Workspace", "checkout-api", "docs-site", "playground",
    ]

    /// User settings temporarily neutralized to clean factory defaults during Splash & the Live Tour
    /// and atomically restored before `Make cmux yours` or on onboarding exit.
    static let tourDemoResetPaths: [[String]] = [
        ChromeStyleSetting.configPath,
        BackdropSelectionSetting.configPath,
        ["appearance", "backdropArt"],
        ["appearance", "displayBackgrounds"],
        ["appearance", "backgroundDark"],
        ["appearance", "backgroundLight"],
        ["appearance", "backgroundDynamic"],
        ["appearance", "backgroundPlacement"],
        ["appearance", "paneBackgrounds"],
        ["appearance", "paneArt", "dark"],
        ["appearance", "paneArt", "light"],
        ["appearance", "wallpaperTint"],
        ["appearance", "wallpaperLighting"],
        WindowBackgroundSetting.opacityPath,
        WindowBackgroundSetting.materialPath,
        ["appearance", "mode"],
        ["appearance", "theme"],
        ["appearance", "appTheme"],
        ["appearance", "themeFile"],
        ["appearance", "themeEdits"],
        ["appearance", "accent"],
        ["appearance", "hue"],
        ["appearance", "saturation"],
        ["appearance", "borders"],
        ["appearance", "sidebarSurface"],
        ["appearance", "cornerFlush"],
        ["appearance", "glassControls"],
        ["appearance", "glassTransparency"],
        ["appearance", "liquidGlass"],
        ["appearance", "tabShape"],
        ["appearance", "tabBarBackground"],
        ["appearance", "titleAreaTone"],
        ["appearance", "titleAreaContrast"],
        ["appearance", "toolbarButtonStyle"],
        ["appearance", "twoTone"],
        ["appearance", "customDensity"],
        NewTabTemplate.configPath,
        DensitySetting.configPath,
        InterfaceSizeSetting.configPath,
        ["tabs", "barPosition"],
        ["tabs", "verticalTabs"],
        ["tabs", "terminalFirst"],
        ["tabs", "newTabKind"],
        ["sidebar", "style"],
        ["sidebar", "density"],
        ["sidebar", "side"],
        ["sidebar", "workspacesAsTabs"],
        ["layout", "mainPane"],
        ["layout", "newPanePlacement"],
        ["layout", "splitSizing"],
        ["layout", "paneSeparation"],
        ["layout", "panePadding"],
        ["layout", "paneBorder"],
        ["layout", "paneCornerRadius"],
        ["agentPane", "display", "presentation"],
        ["agentPane", "display", "transcriptView"],
        ["agentPane", "composerLook"],
        ["ui", "calm"],
    ]

    static let beat2TermScriptPath = "/tmp/cmux-onb-beat2-term.sh"
    static let welcomeTerminalCommand = " sh /tmp/cmux-onb-beat2-term.sh\n"

    static let beat2TermScriptBody = """
    #!/bin/sh
    stty -echo 2>/dev/null
    trap 'stty echo 2>/dev/null; printf "\\033[?25h\\n"; exit 0' INT TERM
    printf '\\033]0;~/webapp\\007\\033[?25l\\033[2J\\033[3J\\033[H'
    printf '\\n \\033[38;2;114;198;255m~/webapp\\033[0m  \\033[38;2;168;146;255mfeat/dark-mode\\033[0m\\n'
    printf ' \\033[38;2;102;222;148m❯\\033[0m \\033[1;38;2;240;244;252mgit diff --stat\\033[0m\\n'
    sleep 0.08
    printf '   \\033[38;2;212;218;230msrc/styles/theme.css\\033[0m      \\033[38;2;86;94;112m│\\033[0m \\033[38;2;168;176;192m24\\033[0m \\033[38;2;88;214;141m++++++++++++\\033[38;2;244;114;114m----\\033[0m\\n'
    printf '   \\033[38;2;212;218;230msrc/components/Header.tsx\\033[0m \\033[38;2;86;94;112m│\\033[0m \\033[38;2;168;176;192m14\\033[0m \\033[38;2;88;214;141m+++++++++\\033[38;2;244;114;114m---\\033[0m\\n'
    sleep 0.12
    printf ' \\033[38;2;102;222;148m❯\\033[0m \\033[1;38;2;240;244;252mbun test\\033[0m\\n'
    sleep 0.14
    printf '   \\033[38;2;88;214;141m✓\\033[0m \\033[38;2;216;222;234mtheme.tokens.test.ts\\033[0m    \\033[38;2;118;126;144m(6)   28ms\\033[0m\\n'
    sleep 0.13
    printf '   \\033[38;2;88;214;141m✓\\033[0m \\033[38;2;216;222;234mHeader.test.tsx\\033[0m         \\033[38;2;118;126;144m(7)   64ms\\033[0m\\n'
    sleep 0.13
    printf '   \\033[38;2;88;214;141m✓\\033[0m \\033[38;2;216;222;234mcontrast.wcag.test.ts\\033[0m   \\033[38;2;118;126;144m(5)   50ms\\033[0m\\n'
    sleep 0.09
    printf '   \\033[1;38;2;88;214;141m18 pass\\033[0m \\033[38;2;118;126;144m· 0 fail · 142ms\\033[0m\\n'
    sleep 0.15
    printf ' \\033[38;2;102;222;148m❯\\033[0m \\033[1;38;2;240;244;252mbun dev\\033[0m\\n'
    sleep 0.14
    printf '   \\033[1;38;2;94;212;255mVITE v6.2.4\\033[0m  \\033[38;2;140;148;166mready in\\033[0m \\033[1;38;2;240;244;252m118 ms\\033[0m\\n'
    printf '   \\033[38;2;88;214;141m➜\\033[0m  \\033[38;2;140;148;166mLocal:\\033[0m   \\033[4;38;2;122;196;255mhttp://localhost:5173/\\033[0m\\n'
    sleep 0.16
    printf '   \\033[38;2;88;214;141m200\\033[0m \\033[38;2;122;196;255mGET\\033[0m  \\033[38;2;206;212;224m/\\033[0m                       \\033[38;2;118;126;144m4ms\\033[0m\\n'
    sleep 0.11
    printf '   \\033[38;2;246;196;83mhmr\\033[0m \\033[38;2;206;212;224msrc/styles/theme.css\\033[0m        \\033[38;2;118;126;144m11ms\\033[0m\\n'
    sleep 3600
    """

    static let splashWebappTermScriptPath = "/tmp/cmux-onb-webapp-term.sh"
    static let splashWebappTermDonePath = "/tmp/cmux-onb-webapp-term.done"
    static let splashWebappTermScriptBody = """
    #!/bin/sh
    stty -echo 2>/dev/null
    printf '\\033]0;~/webapp\\007\\033[?25l\\033[2J\\033[3J\\033[H\\n \\033[38;2;114;198;255m~/webapp\\033[0m  \\033[38;2;168;146;255mfeat/dark-mode\\033[0m\\n \\033[38;2;102;222;148m❯\\033[0m \\033[1;38;2;240;244;252mgit diff --stat\\033[0m\\n   \\033[38;2;212;218;230msrc/styles/theme.css\\033[0m      \\033[38;2;86;94;112m│\\033[0m \\033[38;2;168;176;192m24\\033[0m \\033[38;2;88;214;141m++++++++++++\\033[38;2;244;114;114m----\\033[0m\\n   \\033[38;2;212;218;230msrc/components/Header.tsx\\033[0m \\033[38;2;86;94;112m│\\033[0m \\033[38;2;168;176;192m14\\033[0m \\033[38;2;88;214;141m+++++++++\\033[38;2;244;114;114m---\\033[0m\\n \\033[38;2;102;222;148m❯\\033[0m \\033[1;38;2;240;244;252mbun test\\033[0m\\n   \\033[38;2;88;214;141m✓\\033[0m \\033[38;2;216;222;234mtheme.tokens.test.ts\\033[0m    \\033[38;2;118;126;144m(6)   28ms\\033[0m\\n   \\033[38;2;88;214;141m✓\\033[0m \\033[38;2;216;222;234mHeader.test.tsx\\033[0m         \\033[38;2;118;126;144m(7)   64ms\\033[0m\\n   \\033[38;2;88;214;141m✓\\033[0m \\033[38;2;216;222;234mcontrast.wcag.test.ts\\033[0m   \\033[38;2;118;126;144m(5)   50ms\\033[0m\\n   \\033[1;38;2;88;214;141m18 pass\\033[0m \\033[38;2;118;126;144m· 0 fail · 142ms\\033[0m\\n \\033[38;2;102;222;148m❯\\033[0m \\033[1;38;2;240;244;252mbun dev\\033[0m\\n   \\033[1;38;2;94;212;255mVITE v6.2.4\\033[0m  \\033[38;2;140;148;166mready in\\033[0m \\033[1;38;2;240;244;252m118 ms\\033[0m\\n   \\033[38;2;88;214;141m➜\\033[0m  \\033[38;2;140;148;166mLocal:\\033[0m   \\033[4;38;2;122;196;255mhttp://localhost:5173/\\033[0m\\n   \\033[38;2;246;196;83mhmr\\033[0m \\033[38;2;206;212;224msrc/styles/theme.css\\033[0m        \\033[38;2;118;126;144m11ms\\033[0m\\n'
    touch /tmp/cmux-onb-webapp-term.done
    sleep 3600
    """

    static let checkoutApiTermScriptPath = "/tmp/cmux-onb-api-term.sh"
    static let checkoutApiTermScriptBody = """
    #!/bin/sh
    stty -echo 2>/dev/null
    printf '\\033]0;~/checkout-api\\007\\033[?25l\\033[2J\\033[3J\\033[H\\n \\033[38;2;114;198;255m~/checkout-api\\033[0m  \\033[38;2;168;146;255mfix/tax-rounding\\033[0m\\n \\033[38;2;102;222;148m❯\\033[0m \\033[1;38;2;240;244;252mcargo test --workspace\\033[0m\\n   \\033[38;2;212;218;230mtest tax::rounding_half_up\\033[0m      \\033[38;2;102;110;128m...\\033[0m \\033[38;2;88;214;141mok\\033[0m  \\033[38;2;118;126;144m14ms\\033[0m\\n   \\033[38;2;212;218;230mtest billing::idempotency_key\\033[0m   \\033[38;2;102;110;128m...\\033[0m \\033[38;2;88;214;141mok\\033[0m  \\033[38;2;118;126;144m42ms\\033[0m\\n   \\033[38;2;212;218;230mtest webhooks::stripe_signature\\033[0m \\033[38;2;102;110;128m...\\033[0m \\033[38;2;88;214;141mok\\033[0m  \\033[38;2;118;126;144m31ms\\033[0m\\n   \\033[38;2;212;218;230mtest checkout::calculate_total\\033[0m  \\033[38;2;102;110;128m...\\033[0m \\033[38;2;88;214;141mok\\033[0m  \\033[38;2;118;126;144m19ms\\033[0m\\n   \\033[1;38;2;88;214;141m✓ 14 passed\\033[0m \\033[38;2;118;126;144m· 0 failed · 0.18s\\033[0m\\n \\033[38;2;102;222;148m❯\\033[0m \\033[1;38;2;240;244;252mcargo run --release\\033[0m\\n   \\033[38;2;88;214;141m●\\033[0m \\033[38;2;140;148;166mlistening\\033[0m \\033[4;38;2;122;196;255mhttp://127.0.0.1:8080\\033[0m \\033[38;2;118;126;144m(4 workers)\\033[0m\\n   \\033[38;2;88;214;141m200\\033[0m \\033[38;2;122;196;255mPOST\\033[0m \\033[38;2;212;218;230m/v1/checkout/calculate\\033[0m  \\033[38;2;118;126;144m12ms  tax=413¢\\033[0m\\n   \\033[38;2;88;214;141m200\\033[0m \\033[38;2;122;196;255mGET\\033[0m  \\033[38;2;212;218;230m/healthz\\033[0m                  \\033[38;2;118;126;144m1ms  ok\\033[0m\\n'
    sleep 3600
    """

    static let checkoutApiTerminalCommand = " sh /tmp/cmux-onb-api-term.sh\n"

    /// Off-main checked temp-file helpers (never block main thread; use `FileManager.checked`).
    nonisolated static func writeTempText(_ text: String, toPath path: String) async {
        await Task.detached(priority: .utility) {
            _ = FileManager.checked.createFile(atPath: path, contents: Data(text.utf8))
        }.value
    }

    nonisolated static func ensureTempScript(_ text: String, atPath path: String) async {
        await Task.detached(priority: .utility) {
            if !FileManager.checked.fileExists(atPath: path) {
                _ = FileManager.checked.createFile(atPath: path, contents: Data(text.utf8))
            }
        }.value
    }

    nonisolated static func removeTempFile(atPath path: String) async {
        await Task.detached(priority: .utility) {
            try? FileManager.checked.removeItem(atPath: path)
        }.value
    }

    nonisolated static func tempFileExists(atPath path: String) async -> Bool {
        await Task.detached(priority: .utility) {
            FileManager.checked.fileExists(atPath: path)
        }.value
    }

    // MARK: - Self-Contained Beat 3 Computer Use Search Demo & Beat 4 API Explorer Preview

    static var computerUseSearchURL: URL? {
        makeWebappPreviewURL(splashDarkMode: false)
    }

    static var splashWebappBrowserURL: URL? {
        let html = """
        <!doctype html>
        <html lang="en" class="dark">
        <head>
        <meta charset="utf-8" />
        <title>cmux - The terminal built for multitasking</title>
        <style>
          * { box-sizing: border-box; }
          html, body {
            margin: 0;
            padding: 0;
            height: 100%;
            overflow: hidden;
            background: #0a0a0a;
            color: #ededed;
            font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", system-ui, sans-serif;
            -webkit-font-smoothing: antialiased;
          }
          html { zoom: 0.64; }
          header {
            width: 100%;
            height: 46px;
            display: flex;
            align-items: center;
            justify-content: space-between;
            padding: 0 24px;
            max-width: 760px;
            margin: 0 auto;
          }
          nav {
            display: flex;
            align-items: center;
            gap: 15px;
            font-size: 13px;
            color: #a3a3a3;
          }
          .header-right {
            display: flex;
            align-items: center;
            gap: 10px;
          }
          .cta-split {
            display: inline-flex;
            align-items: stretch;
            overflow: hidden;
            white-space: nowrap;
            border-radius: 9999px;
            background: #ededed;
            color: #0a0a0a;
            font-weight: 500;
            text-decoration: none;
          }
          .cta-split.sm .cta-main {
            display: inline-flex;
            align-items: center;
            gap: 7px;
            padding: 6px 8px 6px 12px;
            font-size: 12px;
          }
          .cta-split.sm .cta-caret {
            display: inline-flex;
            align-items: center;
            padding: 0 9px 0 5px;
            opacity: 0.4;
          }
          .cta-split.lg .cta-main {
            display: inline-flex;
            align-items: center;
            gap: 9px;
            padding: 10px 11px 10px 19px;
            font-size: 15px;
          }
          .cta-split.lg .cta-caret {
            display: inline-flex;
            align-items: center;
            padding: 0 11px 0 7px;
            opacity: 0.35;
          }
          .cta-div {
            width: 1px;
            margin: 8px 0;
            background: rgba(10, 10, 10, 0.12);
          }
          .sun-btn {
            display: inline-flex;
            align-items: center;
            justify-content: center;
            width: 30px;
            height: 30px;
            color: #a3a3a3;
          }
          main {
            width: 100%;
            max-width: 596px;
            margin: 0 auto;
            padding: 18px 24px 16px;
          }
          .brand-row {
            display: flex;
            align-items: center;
            gap: 14px;
            margin-bottom: 16px;
          }
          .brand-row h1 {
            margin: 0;
            font-size: 24px;
            font-weight: 600;
            letter-spacing: -0.025em;
            color: #ededed;
          }
          .tagline {
            margin: 0 0 10px;
            font-size: 18px;
            line-height: 1.5;
            color: #ededed;
          }
          .caret {
            display: inline-block;
            width: 2px;
            height: 1.05em;
            background: rgba(237, 237, 237, 0.72);
            margin-left: 2px;
            border-radius: 0.5px;
            vertical-align: -2px;
          }
          .subtitle {
            margin: 0 0 20px;
            font-size: 15.5px;
            line-height: 1.5;
            color: #a3a3a3;
          }
          .subtitle .u {
            text-decoration: underline;
            text-underline-offset: 3px;
            text-decoration-color: #666666;
          }
          .actions {
            display: flex;
            align-items: center;
            gap: 11px;
            margin-bottom: 22px;
          }
          .gh-btn {
            display: inline-flex;
            align-items: center;
            gap: 8px;
            white-space: nowrap;
            border-radius: 9999px;
            border: 1px solid #262626;
            padding: 10px 19px;
            font-size: 15px;
            font-weight: 500;
            color: #ededed;
          }
          .features-heading {
            margin: 0 0 10px;
            font-size: 12px;
            font-weight: 500;
            letter-spacing: -0.01em;
            color: #a3a3a3;
          }
          .features-list {
            margin: 0;
            padding: 0;
            list-style: none;
            display: flex;
            flex-direction: column;
            gap: 9px;
            font-size: 14.5px;
            line-height: 1.32;
          }
          .features-list li {
            display: flex;
            gap: 11px;
          }
          .dash { color: #a3a3a3; flex-shrink: 0; }
          .features-list strong { font-weight: 500; color: #ededed; }
          .desc { color: #a3a3a3; }
        </style>
        </head>
        <body>
          <header>
            <nav>
              <span>Docs</span>
              <span>Blog</span>
              <span>Changelog</span>
              <span>Community</span>
              <span>Pricing</span>
              <span>GitHub</span>
            </nav>
            <div class="header-right">
              <div class="cta-split sm">
                <span class="cta-main">
                  <svg width="11" height="13.5" viewBox="0 0 814 1000" fill="currentColor" style="transform:translateY(-0.5px)"><path d="M788.1 340.9c-5.8 4.5-108.2 62.2-108.2 190.5 0 148.4 130.3 200.9 134.2 202.2-.6 3.2-20.7 71.9-68.7 141.9-42.8 61.6-87.5 123.1-155.5 123.1s-85.5-39.5-164-39.5c-76.5 0-103.7 40.8-165.9 40.8s-105.6-57.8-155.5-127.4c-58.3-81.6-105.6-208.4-105.6-328.6 0-193 125.6-295.5 249.2-295.5 65.7 0 120.5 43.1 161.7 43.1 39.2 0 100.4-45.8 175.1-45.8 28.3 0 130.3 2.6 197.2 99.2zM554.1 159.4c31.1-36.9 53.1-88.1 53.1-139.3 0-7.1-.6-14.3-1.9-20.1-50.6 1.9-110.8 33.7-147.1 75.8-28.9 32.4-57.2 83.6-57.2 135.4 0 7.8 1.3 15.6 1.9 18.1 3.2.6 8.4 1.3 13.6 1.3 45.4 0 102.5-30.4 137.6-71.2z"/></svg>
                  Download for Mac
                </span>
                <span class="cta-div"></span>
                <span class="cta-caret">
                  <svg width="11" height="11" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.25" stroke-linecap="round" stroke-linejoin="round"><path d="m6 9 6 6 6-6"/></svg>
                </span>
              </div>
              <span class="sun-btn">
                <svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><circle cx="12" cy="12" r="5"/><line x1="12" y1="1" x2="12" y2="3"/><line x1="12" y1="21" x2="12" y2="23"/><line x1="4.22" y1="4.22" x2="5.64" y2="5.64"/><line x1="18.36" y1="18.36" x2="19.78" y2="19.78"/><line x1="1" y1="12" x2="3" y2="12"/><line x1="21" y1="12" x2="23" y2="12"/><line x1="4.22" y1="19.78" x2="5.64" y2="18.36"/><line x1="18.36" y1="5.64" x2="19.78" y2="4.22"/></svg>
              </span>
            </div>
          </header>
          <main>
            <div class="brand-row">
              <svg width="46" height="46" viewBox="0 0 256 256" fill="none">
                <defs>
                  <linearGradient id="bg" x1="128" y1="12" x2="128" y2="244" gradientUnits="userSpaceOnUse">
                    <stop offset="0%" stop-color="#ffffff"/>
                    <stop offset="100%" stop-color="#eceef2"/>
                  </linearGradient>
                  <linearGradient id="chev" x1="88" y1="128" x2="180" y2="128" gradientUnits="userSpaceOnUse">
                    <stop offset="0%" stop-color="#22d3ee"/>
                    <stop offset="52%" stop-color="#3b82f6"/>
                    <stop offset="100%" stop-color="#6366f1"/>
                  </linearGradient>
                  <filter id="glow" x="-30%" y="-30%" width="160%" height="160%">
                    <feDropShadow dx="0" dy="3" stdDeviation="8" flood-color="#3b82f6" flood-opacity="0.45"/>
                  </filter>
                </defs>
                <rect x="8" y="8" width="240" height="240" rx="56" fill="url(#bg)"/>
                <path d="M91 65 L179 128 L91 191 L91 151 L139 128 L91 105 Z" fill="url(#chev)" filter="url(#glow)"/>
              </svg>
              <h1>cmux</h1>
            </div>
            <p class="tagline">The terminal built for multitasking<span class="caret"></span></p>
            <p class="subtitle">Free and open source native macOS terminal built on Ghostty. Vertical tabs, notification rings when agents need attention, split panes, and a <span class="u">CLI</span> for programmability.</p>
            <div class="actions">
              <div class="cta-split lg">
                <span class="cta-main">
                  <svg width="14.5" height="18" viewBox="0 0 814 1000" fill="currentColor" style="transform:translateY(-0.5px)"><path d="M788.1 340.9c-5.8 4.5-108.2 62.2-108.2 190.5 0 148.4 130.3 200.9 134.2 202.2-.6 3.2-20.7 71.9-68.7 141.9-42.8 61.6-87.5 123.1-155.5 123.1s-85.5-39.5-164-39.5c-76.5 0-103.7 40.8-165.9 40.8s-105.6-57.8-155.5-127.4c-58.3-81.6-105.6-208.4-105.6-328.6 0-193 125.6-295.5 249.2-295.5 65.7 0 120.5 43.1 161.7 43.1 39.2 0 100.4-45.8 175.1-45.8 28.3 0 130.3 2.6 197.2 99.2zM554.1 159.4c31.1-36.9 53.1-88.1 53.1-139.3 0-7.1-.6-14.3-1.9-20.1-50.6 1.9-110.8 33.7-147.1 75.8-28.9 32.4-57.2 83.6-57.2 135.4 0 7.8 1.3 15.6 1.9 18.1 3.2.6 8.4 1.3 13.6 1.3 45.4 0 102.5-30.4 137.6-71.2z"/></svg>
                  Download for Mac
                </span>
                <span class="cta-div"></span>
                <span class="cta-caret">
                  <svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.25" stroke-linecap="round" stroke-linejoin="round"><path d="m6 9 6 6 6-6"/></svg>
                </span>
              </div>
              <div class="gh-btn">
                <svg width="15" height="15" viewBox="0 0 24 24" fill="currentColor"><path d="M12 0c-6.626 0-12 5.373-12 12 0 5.302 3.438 9.8 8.207 11.387.599.111.793-.261.793-.577v-2.234c-3.338.726-4.033-1.416-4.033-1.416-.546-1.387-1.333-1.756-1.333-1.756-1.089-.745.083-.729.083-.729 1.205.084 1.839 1.237 1.839 1.237 1.07 1.834 2.807 1.304 3.492.997.107-.775.418-1.305.762-1.604-2.665-.305-5.467-1.334-5.467-5.931 0-1.311.469-2.381 1.236-3.221-.124-.303-.535-1.524.117-3.176 0 0 1.008-.322 3.301 1.23.957-.266 1.983-.399 3.003-.404 1.02.005 2.047.138 3.006.404 2.291-1.552 3.297-1.23 3.297-1.23.653 1.653.242 2.874.118 3.176.77.84 1.235 1.911 1.235 3.221 0 4.609-2.807 5.624-5.479 5.921.43.372.823 1.102.823 2.222v3.293c0 .319.192.694.801.576 4.765-1.589 8.199-6.086 8.199-11.386 0-6.627-5.373-12-12-12z"/></svg>
                View on GitHub
              </div>
            </div>
            <section>
              <h2 class="features-heading">Features</h2>
              <ul class="features-list">
                <li><span class="dash">-</span><span><strong>Vertical tabs</strong><span class="desc">: sidebar shows git branch, working directory, ports, and notification text</span></span></li>
                <li><span class="dash">-</span><span><strong>Notification rings</strong><span class="desc">: panes light up when agents need attention</span></span></li>
                <li><span class="dash">-</span><span><strong>In-app browser</strong><span class="desc">: split a browser alongside your terminal with a scriptable API</span></span></li>
                <li><span class="dash">-</span><span><strong>Split panes</strong><span class="desc">: horizontal and vertical splits within each tab</span></span></li>
              </ul>
            </section>
          </main>
        </body>
        </html>
        """
        let b64 = Data(html.utf8).base64EncodedString()
        return URL(string: "data:text/html;charset=utf-8;cmux-demo=cmux.com;base64,\(b64)")
    }

    static func makeWebappPreviewURL(splashDarkMode: Bool) -> URL? {
        let splashZoomCSS = splashDarkMode ? "html { zoom: 0.72; }" : ""
        let splashBootJS = splashDarkMode
            ? "window.__cuSelectDark(); window.__cuSelectTab('tokens');"
            : ""
        let html = """
        <!doctype html>
        <html lang="en"\(splashDarkMode ? " class=\"dark\"" : "")>
        <head>
        <meta charset="utf-8" />
        <title>localhost:5173 — webapp</title>
        <style>
          \(splashZoomCSS)
          :root {
            --bg: #fbfbfa;
            --surface-active: #ffffff;
            --surface-hover: #f2f2f0;
            --border: rgba(0, 0, 0, 0.08);
            --border-strong: rgba(0, 0, 0, 0.14);
            --text: #141416;
            --text-secondary: #5c5e66;
            --text-muted: #767882;
            --btn-bg: #141416;
            --btn-fg: #fbfbfa;
            --chip-shadow: 0 1px 2px rgba(0, 0, 0, 0.06), 0 0 0 0.5px rgba(0, 0, 0, 0.06);
            --ok: #15803d;
            --focus: #2563eb;
          }
          html.dark {
            --bg: #101113;
            --surface-active: #1c1d21;
            --surface-hover: #16171a;
            --border: #232429;
            --border-strong: #32343b;
            --text: #ededef;
            --text-secondary: #989aa3;
            --text-muted: #6f717a;
            --btn-bg: #ededef;
            --btn-fg: #101113;
            --chip-shadow: 0 1px 2px rgba(0, 0, 0, 0.35);
            --ok: #34b267;
            --focus: #60a5fa;
          }
          * { box-sizing: border-box; }
          html, body {
            margin: 0;
            padding: 0;
            background: var(--bg);
            color: var(--text);
            font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", system-ui, sans-serif;
            font-size: 13px;
            line-height: 1.5;
            -webkit-font-smoothing: antialiased;
          }
          button:focus-visible {
            outline: 2px solid var(--focus);
            outline-offset: 2px;
          }
          .topbar { position: sticky; top: 0; z-index: 10; display: flex; align-items: center; justify-content: space-between; height: 44px; padding: 0 clamp(20px, 3.5vw, 40px); background: var(--bg); border-bottom: 1px solid var(--border); }
          .crumb {
            display: inline-flex;
            align-items: center;
            gap: 6px;
            font-size: 12.5px;
            font-weight: 500;
            letter-spacing: -0.01em;
          }
          .crumb .slash { color: var(--text-muted); font-weight: 400; }
          .crumb .page { color: var(--text-secondary); font-weight: 400; }
          .seg {
            display: inline-flex;
            align-items: center;
            padding: 2px;
            border-radius: 7px;
            background: var(--surface-hover);
            border: 1px solid var(--border);
          }
          .seg button {
            height: 24px;
            padding: 0 10px;
            border: none;
            border-radius: 5px;
            background: transparent;
            color: var(--text-muted);
            font-family: inherit;
            font-size: 11.5px;
            font-weight: 500;
            cursor: pointer;
            transition: color 150ms ease, transform 100ms ease;
          }
          .seg button:hover { color: var(--text); }
          .seg button.active {
            background: var(--surface-active);
            color: var(--text);
            box-shadow: var(--chip-shadow);
          }
          .seg button.hit { transform: scale(0.96); }
          .tabs { display: flex; gap: 20px; padding: 0 clamp(20px, 3.5vw, 40px); border-bottom: 1px solid var(--border); background: var(--bg); }
          .tab {
            position: relative;
            padding: 10px 0;
            border: none;
            background: transparent;
            color: var(--text-muted);
            font-family: inherit;
            font-size: 12.5px;
            font-weight: 500;
            cursor: pointer;
            transition: color 150ms ease;
          }
          .tab:hover { color: var(--text-secondary); }
          .tab.active { color: var(--text); }
          .tab.active::after {
            content: "";
            position: absolute;
            left: 0;
            right: 0;
            bottom: -1px;
            height: 1.5px;
            background: var(--text);
          }
          main { width: 100%; padding: clamp(16px, 2.8vh, 28px) clamp(20px, 3.5vw, 40px) clamp(22px, 3.5vh, 36px); display: flex; flex-direction: column; gap: clamp(20px, 3vh, 32px); }
          .section-head {
            display: flex;
            align-items: baseline;
            justify-content: space-between;
            padding-bottom: 10px;
            border-bottom: 1px solid var(--border);
          }
          .section-title {
            font-size: 12px;
            font-weight: 600;
            letter-spacing: -0.01em;
            color: var(--text);
          }
          .section-meta {
            font-family: "SF Mono", ui-monospace, Menlo, monospace;
            font-size: 11px;
            color: var(--text-muted);
            font-variant-numeric: tabular-nums;
          }
          .rows {
            display: flex;
            flex-direction: column;
          }
          .trow {
            display: flex;
            align-items: center;
            justify-content: space-between;
            height: 36px;
            padding: 0 4px;
            border-bottom: 1px solid var(--border);
            transition: background-color 150ms ease;
          }
          .trow.highlight {
            background: var(--surface-hover);
            padding: 0 8px;
            margin: 0 -4px;
            border-radius: 5px;
          }
          .tleft { display: inline-flex; align-items: center; gap: 10px; min-width: 0; }
          .swatch {
            width: 11px;
            height: 11px;
            border-radius: 2.5px;
            border: 1px solid var(--border-strong);
            flex-shrink: 0;
          }
          .tname {
            font-family: "SF Mono", ui-monospace, Menlo, monospace;
            font-size: 11.5px;
            color: var(--text);
          }
          .tval {
            font-family: "SF Mono", ui-monospace, Menlo, monospace;
            font-size: 11.5px;
            color: var(--text-secondary);
            font-variant-numeric: tabular-nums;
          }
          .check-item {
            border-bottom: 1px solid var(--border);
          }
          .check-row {
            width: 100%;
            display: flex;
            align-items: center;
            justify-content: space-between;
            gap: 12px;
            padding: 11px 4px;
            border: none;
            background: transparent;
            color: var(--text);
            font-family: inherit;
            text-align: left;
            cursor: pointer;
            transition: background-color 150ms ease;
          }
          .check-row:hover { background: var(--surface-hover); }
          .check-row.hit { background: var(--surface-hover); }
          .check-l { display: inline-flex; align-items: center; gap: 10px; min-width: 0; }
          .cmark {
            width: 14px;
            height: 14px;
            display: inline-flex;
            align-items: center;
            justify-content: center;
            flex-shrink: 0;
            color: var(--text-muted);
          }
          .cmark::before {
            content: "";
            width: 5px;
            height: 5px;
            border-radius: 99px;
            background: var(--border-strong);
          }
          .cmark.done::before {
            display: none;
          }
          .cmark svg { display: none; }
          .cmark.done svg {
            display: block;
            color: var(--text);
          }
          .ctitle { font-size: 12.5px; font-weight: 500; color: var(--text); }
          .csub {
            font-family: "SF Mono", ui-monospace, Menlo, monospace;
            font-size: 11px;
            color: var(--text-muted);
            font-variant-numeric: tabular-nums;
          }
          .chev {
            font-size: 13px;
            color: var(--text-muted);
            transition: transform 150ms ease;
          }
          .check-item.open .chev { transform: rotate(90deg); }
          .check-detail {
            display: none;
            padding: 0 4px 12px 28px;
            font-family: "SF Mono", ui-monospace, Menlo, monospace;
            font-size: 11px;
            line-height: 1.55;
            color: var(--text-secondary);
          }
          .check-item.open .check-detail { display: block; }
          .footer {
            display: flex;
            align-items: center;
            justify-content: space-between;
            padding-top: 4px;
          }
          .status {
            display: inline-flex;
            align-items: center;
            gap: 8px;
            font-size: 12px;
            color: var(--text-secondary);
          }
          .sdot {
            display: inline-flex;
            align-items: center;
            justify-content: center;
            width: 6px;
            height: 6px;
            border-radius: 99px;
            background: var(--text-muted);
            color: transparent;
            flex-shrink: 0;
            transition: width 180ms ease-out, height 180ms ease-out, background-color 160ms ease, color 160ms ease;
          }
          .sdot svg { display: none; }
          .sdot.ok {
            width: 15px;
            height: 15px;
            background: var(--ok);
            color: #ffffff;
          }
          .sdot.ok svg { display: block; }
          .approve-btn {
            height: 30px;
            padding: 0 13px;
            border-radius: 6px;
            border: 1px solid transparent;
            background: var(--btn-bg);
            color: var(--btn-fg);
            font-family: inherit;
            font-size: 12px;
            font-weight: 500;
            letter-spacing: -0.01em;
            cursor: pointer;
            transition: transform 100ms ease, opacity 150ms ease;
          }
          .approve-btn:hover { opacity: 0.9; }
          .approve-btn:active,
          .approve-btn.pressed { opacity: 0.78; }
          .approve-btn.verified {
            background: transparent;
            color: var(--text-secondary);
            border-color: var(--border-strong);
          }
          @media (max-height: 420px) { .topbar { height: 38px; } .tab { padding: 8px 0; } main { padding: 14px clamp(20px, 3.5vw, 40px) 18px; gap: 18px; } .section-head { padding-bottom: 7px; } .check-row { padding: 8px 4px; } .check-detail { padding: 0 4px 8px 28px; } }
          @media (prefers-reduced-motion: reduce) {
            *, *::before, *::after { transition: none !important; }
          }
        </style>
        </head>
        <body>
          <header class="topbar">
            <div class="crumb"><span>webapp</span><span class="slash">/</span><span class="page">theme</span></div>
            <div class="seg" role="group" aria-label="Theme">
              <button type="button" id="themeLight" class="active">Light</button>
              <button type="button" id="themeDark">Dark</button>
            </div>
          </header>

          <nav class="tabs" aria-label="Views">
            <button type="button" id="tabOverview" class="tab active">Overview</button>
            <button type="button" id="tabTokens" class="tab">Tokens</button>
            <button type="button" id="tabChecks" class="tab">Checks</button>
          </nav>

          <main>
            <section id="tokenList">
              <div class="section-head">
                <span class="section-title">Color tokens</span>
                <span class="section-meta" id="tokenMeta">src/styles/theme.css</span>
              </div>
              <div class="rows">
                <div class="trow" data-tok="surface"><div class="tleft"><span class="swatch" id="swSurface" style="background:#fbfbfa"></span><span class="tname">--surface</span></div><span class="tval" id="vSurface">#fbfbfa</span></div>
                <div class="trow" data-tok="raised"><div class="tleft"><span class="swatch" id="swRaised" style="background:#ffffff"></span><span class="tname">--surface-raised</span></div><span class="tval" id="vRaised">#ffffff</span></div>
                <div class="trow" data-tok="hover"><div class="tleft"><span class="swatch" id="swHover" style="background:#f2f2f0"></span><span class="tname">--surface-hover</span></div><span class="tval" id="vHover">#f2f2f0</span></div>
                <div class="trow" data-tok="text"><div class="tleft"><span class="swatch" id="swText" style="background:#141416"></span><span class="tname">--text-primary</span></div><span class="tval" id="vText">#141416</span></div>
                <div class="trow" data-tok="muted"><div class="tleft"><span class="swatch" id="swMuted" style="background:#767882"></span><span class="tname">--text-muted</span></div><span class="tval" id="vMuted">#767882</span></div>
                <div class="trow" data-tok="border"><div class="tleft"><span class="swatch" id="swBorder" style="background:rgba(0,0,0,0.08)"></span><span class="tname">--border-subtle</span></div><span class="tval" id="vBorder">rgba(0,0,0,0.08)</span></div>
              </div>
            </section>

            <section>
              <div class="section-head">
                <span class="section-title">Checks</span>
                <span class="section-meta" id="checkCount">1 / 3 verified</span>
              </div>
              <div class="rows">
                <div class="check-item" id="itemHeader">
                  <button type="button" class="check-row" id="rowHeader">
                    <span class="check-l">
                      <span class="cmark done" aria-hidden="true"><svg width="12" height="12" viewBox="0 0 12 12" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><path d="M2.5 6.2 4.8 8.5 9.5 3.5"/></svg></span>
                      <span class="ctitle">Header theme switch</span>
                    </span>
                    <span class="chev" aria-hidden="true">›</span>
                  </button>
                  <div class="check-detail">prefers-color-scheme: dark synced · 0 ms flash on reload · 18/18 tests</div>
                </div>
                <div class="check-item" id="itemFocus">
                  <button type="button" class="check-row" id="rowFocus">
                    <span class="check-l">
                      <span class="cmark" id="boxFocus" aria-hidden="true"><svg width="12" height="12" viewBox="0 0 12 12" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><path d="M2.5 6.2 4.8 8.5 9.5 3.5"/></svg></span>
                      <span class="ctitle">Focus and keyboard contrast</span>
                    </span>
                    <span class="csub" id="mContrast">15.2:1</span>
                  </button>
                </div>
                <div class="check-item">
                  <button type="button" class="check-row" id="rowMotion">
                    <span class="check-l">
                      <span class="cmark" id="boxMotion" aria-hidden="true"><svg width="12" height="12" viewBox="0 0 12 12" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><path d="M2.5 6.2 4.8 8.5 9.5 3.5"/></svg></span>
                      <span class="ctitle">Reduced motion fallback</span>
                    </span>
                    <span class="csub">verified</span>
                  </button>
                </div>
              </div>
            </section>

            <footer class="footer">
              <span class="status">
                <span class="sdot" id="sdot" aria-hidden="true"><svg width="9" height="9" viewBox="0 0 12 12" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M2.5 6.2 4.8 8.5 9.5 3.5"/></svg></span>
                <span id="statusText">Ready to verify</span>
              </span>
              <button type="button" class="approve-btn" id="verifyBtn">Approve build</button>
            </footer>
          </main>

          <script>
            const root = document.documentElement;
            const themeLight = document.getElementById('themeLight');
            const themeDark = document.getElementById('themeDark');
            const tabOverview = document.getElementById('tabOverview');
            const tabTokens = document.getElementById('tabTokens');
            const tabChecks = document.getElementById('tabChecks');
            const mContrast = document.getElementById('mContrast');
            const tokenMeta = document.getElementById('tokenMeta');
            const itemHeader = document.getElementById('itemHeader');
            const rowHeader = document.getElementById('rowHeader');
            const rowFocus = document.getElementById('rowFocus');
            const rowMotion = document.getElementById('rowMotion');
            const boxFocus = document.getElementById('boxFocus');
            const boxMotion = document.getElementById('boxMotion');
            const checkCount = document.getElementById('checkCount');
            const sdot = document.getElementById('sdot');
            const statusText = document.getElementById('statusText');
            const verifyBtn = document.getElementById('verifyBtn');
            let scrollRaf = 0;

            function setTokenValues(dark) {
              mContrast.textContent = dark ? '16.4:1' : '15.2:1';
              document.getElementById('vSurface').textContent = dark ? '#101113' : '#fbfbfa';
              document.getElementById('swSurface').style.background = dark ? '#101113' : '#fbfbfa';
              document.getElementById('vRaised').textContent = dark ? '#1c1d21' : '#ffffff';
              document.getElementById('swRaised').style.background = dark ? '#1c1d21' : '#ffffff';
              document.getElementById('vHover').textContent = dark ? '#16171a' : '#f2f2f0';
              document.getElementById('swHover').style.background = dark ? '#16171a' : '#f2f2f0';
              document.getElementById('vText').textContent = dark ? '#ededef' : '#141416';
              document.getElementById('swText').style.background = dark ? '#ededef' : '#141416';
              document.getElementById('vMuted').textContent = dark ? '#6f717a' : '#767882';
              document.getElementById('swMuted').style.background = dark ? '#6f717a' : '#767882';
              document.getElementById('vBorder').textContent = dark ? '#232429' : 'rgba(0,0,0,0.08)';
              document.getElementById('swBorder').style.background = dark ? '#232429' : 'rgba(0,0,0,0.08)';
            }

            window.__cuReset = () => {
              if (scrollRaf) { cancelAnimationFrame(scrollRaf); scrollRaf = 0; }
              window.scrollTo(0, 0);
              root.classList.remove('dark');
              themeLight.classList.add('active');
              themeDark.classList.remove('active', 'hit');
              setTokenValues(false);
              tabOverview.classList.add('active');
              tabTokens.classList.remove('active');
              tabChecks.classList.remove('active');
              tokenMeta.textContent = 'src/styles/theme.css';
              document.querySelectorAll('.trow').forEach(r => r.classList.remove('highlight'));
              itemHeader.classList.remove('open');
              rowHeader.classList.remove('hit');
              rowFocus.classList.remove('hit');
              rowMotion.classList.remove('hit');
              boxFocus.classList.remove('done');
              boxMotion.classList.remove('done');
              checkCount.textContent = '1 / 3 verified';
              sdot.classList.remove('ok');
              statusText.textContent = 'Ready to verify';
              verifyBtn.classList.remove('pressed', 'verified');
              verifyBtn.textContent = 'Approve build';
            };

            window.__cuSelectDark = () => {
              themeDark.classList.add('hit');
              setTimeout(() => themeDark.classList.remove('hit'), 130);
              root.classList.add('dark');
              themeLight.classList.remove('active');
              themeDark.classList.add('active');
              setTokenValues(true);
            };

            window.__cuSelectTab = (name) => {
              tabOverview.classList.toggle('active', name === 'overview');
              tabTokens.classList.toggle('active', name === 'tokens');
              tabChecks.classList.toggle('active', name === 'checks');
              if (name === 'tokens') {
                tokenMeta.textContent = '4 tokens updated';
                document.querySelectorAll('.trow').forEach((r, idx) => {
                  if (idx === 0 || idx === 5) r.classList.add('highlight');
                });
              }
            };

            window.__cuSmoothScroll = (targetY, durationMs) => {
              if (scrollRaf) cancelAnimationFrame(scrollRaf);
              const startY = window.scrollY;
              const maxScroll = Math.max(0, document.documentElement.scrollHeight - window.innerHeight);
              const destY = Math.min(maxScroll, Math.max(0, targetY));
              const start = performance.now();
              const step = (now) => {
                const u = Math.min(1, (now - start) / durationMs);
                const ease = u < 0.5 ? 4 * u * u * u : 1 - Math.pow(-2 * u + 2, 3) / 2;
                window.scrollTo(0, startY + (destY - startY) * ease);
                if (u < 1) { scrollRaf = requestAnimationFrame(step); } else { scrollRaf = 0; }
              };
              scrollRaf = requestAnimationFrame(step);
            };

            window.__cuExpandHeader = () => {
              rowHeader.classList.add('hit');
              setTimeout(() => rowHeader.classList.remove('hit'), 140);
              itemHeader.classList.add('open');
              const maxScroll = Math.max(0, document.documentElement.scrollHeight - window.innerHeight);
              if (maxScroll > window.scrollY) {
                window.__cuSmoothScroll(maxScroll, 260);
              }
            };

            window.__cuToggleFocus = () => {
              rowFocus.classList.add('hit');
              setTimeout(() => rowFocus.classList.remove('hit'), 140);
              boxFocus.classList.add('done');
              checkCount.textContent = '2 / 3 verified';
            };

            window.__cuToggleMotion = () => {
              rowMotion.classList.add('hit');
              setTimeout(() => rowMotion.classList.remove('hit'), 140);
              boxMotion.classList.add('done');
              checkCount.textContent = '3 / 3 verified';
            };

            window.__cuPressVerify = () => {
              verifyBtn.classList.add('pressed');
              setTimeout(() => {
                verifyBtn.classList.remove('pressed');
                verifyBtn.classList.add('verified');
                verifyBtn.textContent = 'Approved';
                sdot.classList.add('ok');
                statusText.textContent = 'Verified by Browser Use';
              }, 110);
            };
            \(splashBootJS)
          </script>
        </body>
        </html>
        """
        let b64 = Data(html.utf8).base64EncodedString()
        return URL(string: "data:text/html;charset=utf-8;cmux-demo=localhost:5173;base64,\(b64)")
    }

    static var apiExplorerPreviewURL: URL? {
        let html = """
        <!doctype html>
        <html lang="en">
        <head>
        <meta charset="utf-8" />
        <title>localhost:8080 — checkout-api</title>
        <style>
          :root { color-scheme: dark; }
          body { margin: 0; font-family: -apple-system, BlinkMacSystemFont, sans-serif; background: #0d0f14; color: #f2f4f8; padding: 14px 16px; -webkit-font-smoothing: antialiased; }
          .top { display: flex; flex-wrap: wrap; align-items: center; justify-content: space-between; gap: 8px; margin-bottom: 12px; }
          .ep { font-family: ui-monospace, Menlo, monospace; font-size: 12px; display: flex; align-items: center; gap: 8px; min-width: 0; }
          .m { padding: 2px 7px; border-radius: 6px; background: rgba(114,186,255,.16); color: #9bd0ff; font-weight: 700; font-size: 10.5px; flex-shrink: 0; }
          .ok { font-family: ui-monospace, Menlo, monospace; font-size: 11px; color: #6ce094; background: rgba(96,228,148,.12); padding: 3px 9px; border-radius: 99px; white-space: nowrap; flex-shrink: 0; }
          pre { margin: 0; padding: 12px 14px; border-radius: 10px; background: #141822; border: 1px solid #232838; font-family: ui-monospace, Menlo, monospace; font-size: 11.5px; line-height: 1.55; color: #cfd8ea; overflow: hidden; }
          .k { color: #8ec5ff; } .n { color: #ffd28c; } .s { color: #8ff0b0; }
        </style>
        </head>
        <body>
          <div class="top">
            <div class="ep"><span class="m">POST</span><span>/v1/checkout/calculate</span></div>
            <div class="ok">200 OK · 12ms</div>
          </div>
          <pre>{
          <span class="k">"subtotal_cents"</span>: <span class="n">4999</span>,
          <span class="k">"tax_rate"</span>: <span class="n">0.0825</span>,
          <span class="k">"tax_cents"</span>: <span class="n">413</span>,
          <span class="k">"rounding"</span>: <span class="s">"half_up"</span>,
          <span class="k">"total_cents"</span>: <span class="n">5412</span>
        }</pre>
        </body>
        </html>
        """
        let b64 = Data(html.utf8).base64EncodedString()
        return URL(string: "data:text/html;charset=utf-8;cmux-demo=localhost:8080/v1/checkout;base64,\(b64)")
    }

    static var darkModePreviewURL: URL? {
        let html = """
        <!doctype html>
        <html lang="en">
        <head>
        <meta charset="utf-8" />
        <title>localhost:5173 — Dark Mode Preview</title>
        <style>
          :root { color-scheme: dark; }
          body { margin: 0; font-family: -apple-system, BlinkMacSystemFont, sans-serif; background: #0d0f14; color: #f4f6fa; -webkit-font-smoothing: antialiased; }
          header { display: flex; align-items: center; justify-content: space-between; padding: 18px 24px; border-bottom: 1px solid #1e222d; }
          .brand { font-weight: 600; font-size: 15px; display: flex; align-items: center; gap: 10px; }
          .dot { width: 8px; height: 8px; border-radius: 99px; background: #5ae692; box-shadow: 0 0 10px #5ae692; }
          .pill { padding: 6px 12px; border-radius: 99px; background: #181c26; border: 1px solid #2b3142; color: #dbe4f6; font-size: 12px; }
          main { padding: 24px; display: grid; gap: 14px; }
          .card { background: #141821; border: 1px solid #232838; border-radius: 14px; padding: 18px; }
          .k { font-size: 11px; color: #8c96ab; text-transform: uppercase; letter-spacing: .08em; }
          .v { font-size: 26px; font-weight: 600; margin-top: 6px; letter-spacing: -.02em; }
          .grid { display: grid; grid-template-columns: 1fr 1fr; gap: 12px; }
          .ok { color: #6ce094; font-size: 12px; margin-top: 6px; }
        </style>
        </head>
        <body>
          <header>
            <div class="brand"><span class="dot"></span>webapp · Dark Mode</div>
            <div class="pill">Contrast 14.2:1 · AA Pass</div>
          </header>
          <main>
            <div class="grid">
              <div class="card"><div class="k">Surface Token</div><div class="v">#0d0f14</div><div class="ok">✓ prefers-color-scheme</div></div>
              <div class="card"><div class="k">Tests</div><div class="v">18 / 18</div><div class="ok">✓ 142ms via bun test</div></div>
            </div>
            <div class="card">
              <div class="k">Live Verification</div>
              <div style="margin-top:8px;font-size:13.5px;color:#b8c2d8;line-height:1.5">Header tokens, border hairlines, and text contrast verified across dark surfaces.</div>
            </div>
          </main>
        </body>
        </html>
        """
        let b64 = Data(html.utf8).base64EncodedString()
        return URL(string: "data:text/html;charset=utf-8;cmux-demo=localhost:5173;base64,\(b64)")
    }

}
