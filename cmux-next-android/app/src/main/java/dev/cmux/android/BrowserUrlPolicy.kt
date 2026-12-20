package dev.cmux.android

import java.net.URI
import java.net.URLEncoder
import java.util.Locale

/**
 * Boundaries around Android's WebView. Never hand it a Mac file, a local server
 * address, an intent or a URL with credentials. Those aren't phone resources.
 */
internal const val DEFAULT_BROWSER_OPEN_PLACEMENT = "automatic"

/** Resolve the default placement only for a tab that has not chosen its own
 * destination. A tab-level choice survives settings changes, while new tabs
 * and untouched restored tabs follow the live account preference. */
internal fun browserTabMirror(url: String, preference: String?, explicitChoice: Boolean, current: Boolean): Boolean =
    if (explicitChoice) current else BrowserUrlPolicy.mirror(url, preference)

internal object BrowserUrlPolicy {
    private val scheme = Regex("^[a-zA-Z][a-zA-Z0-9.+-]*:")
    private val hostPort = Regex("^[A-Za-z0-9.-]+:[0-9]{1,5}([/?#].*)?$")
    private val ipLiteral = Regex("(?:0[xX][0-9a-fA-F]+|[0-9]+)(?:\\.(?:0[xX][0-9a-fA-F]+|[0-9]+))*")
    private val signInHosts = setOf(
        "github.com", "gitlab.com", "bitbucket.org", "linear.app", "vercel.com", "netlify.com",
        "notion.so", "notion.site", "figma.com", "slack.com", "discord.com", "docs.google.com",
        "drive.google.com", "mail.google.com", "calendar.google.com", "console.cloud.google.com",
        "accounts.google.com", "appstoreconnect.apple.com", "developer.apple.com", "icloud.com",
        "console.aws.amazon.com", "portal.azure.com", "dashboard.stripe.com", "app.datadoghq.com",
        "sentry.io", "atlassian.net", "1password.com", "cloudflare.com", "chatgpt.com", "claude.ai",
        "console.anthropic.com", "platform.openai.com", "x.com", "twitter.com", "linkedin.com",
        "facebook.com", "instagram.com",
    )
    private val signInPrefixes = setOf(
        "login", "signin", "auth", "accounts", "account", "sso", "id", "admin", "dashboard", "console", "portal"
    )
    private val signInPaths = setOf("login", "signin", "sign-in", "sign_in", "oauth", "sso", "auth", "authorize", "saml")

    fun normalize(raw: String): String? {
        val value = raw.trim()
        if (value.isEmpty() || value.length > 8192 || value.any { it.isISOControl() || it == '\\' }) return null
        val address = when {
            hostPort.matches(value) -> "http://$value"
            scheme.containsMatchIn(value) -> value
            value.startsWith("/") || value.startsWith(".") -> return null
            else -> "https://$value"
        }
        val parsed = parse(address) ?: return null
        return parsed.toASCIIString()
    }

    fun addressOrSearch(raw: String, engine: String?): String? {
        val value = raw.trim()
        if (value.isEmpty() || value.length > 8192 || value.any(Char::isISOControl)) return null
        if (scheme.containsMatchIn(value) || value.startsWith('/') || value.contains('\\') || '@' in value ||
            (!value.contains(' ') && ('.' in value || value == "localhost"))
        ) return normalize(value)
        val base = when (engine) {
            "DuckDuckGo" -> "https://duckduckgo.com/?q="
            "Bing" -> "https://www.bing.com/search?q="
            else -> "https://www.google.com/search?q="
        }
        return base + URLEncoder.encode(value, "UTF-8")
    }

    private fun parse(url: String): URI? {
        val uri = runCatching { URI(url) }.getOrNull() ?: return null
        if (uri.scheme?.lowercase(Locale.ROOT) !in setOf("http", "https") || uri.host.isNullOrBlank()) return null
        if (uri.rawUserInfo != null || uri.rawAuthority.endsWith(':') || uri.port !in -1..65535 || uri.port == 0) return null
        if (uri.host.trimEnd('.').isEmpty()) return null
        return uri
    }

    fun label(url: String): String = parse(url)?.host?.removePrefix("www.")
        ?: if (isHtmlFile(url)) "HTML file" else "Search or enter address"

    fun isHtmlFile(url: String): Boolean = browserHtmlPath(url) != null

    // Treat ambiguous numeric addresses and IPv6 as Mac destinations. In particular,
    // Chromium resolves legacy numeric forms such as 127.1 and hexadecimal addresses.
    private fun local(host: String): Boolean =
        '.' !in host || ':' in host || ipLiteral.matches(host) ||
            host.substringAfterLast('.').toLongOrNull() != null ||
            listOf(".localhost", ".local", ".internal", ".home.arpa", ".ts.net", ".invalid").any { host.endsWith(it) }

    fun isAllowed(url: String): Boolean {
        val uri = parse(url) ?: return false
        return uri.scheme.equals("https", true) && !local(uri.host.lowercase(Locale.ROOT).trimEnd('.'))
    }

    fun mirror(url: String, preference: String?): Boolean {
        if (preference == "stream") return true
        if (url.isBlank() || url == "about:blank") return preference == "automatic"
        if (isHtmlFile(url) || BrowserPreview.parse(url) != null) return false
        val uri = parse(url) ?: return true
        val host = uri.host.lowercase(Locale.ROOT).trimEnd('.').removePrefix("www.")
        if (local(host)) return true
        if (preference != "automatic") return false
        return signInHosts.any { host == it || host.endsWith(".$it") } ||
            host.substringBefore('.') in signInPrefixes ||
            uri.path.orEmpty().trimStart('/').substringBefore('/').lowercase(Locale.ROOT) in signInPaths
    }
}
