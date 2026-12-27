package dev.cmux.android

import java.net.URI
import java.net.URLDecoder
import java.net.URLEncoder
import java.security.MessageDigest
import java.security.SecureRandom
import java.time.ZonedDateTime
import java.time.format.DateTimeFormatter
import java.util.Base64
import kotlin.random.Random
import org.json.JSONObject

enum class IdentityIssue { DECLINED, CHANGED_KEY, SIGNED_OUT, OFFLINE, OTHER }

/** Only locally authored messages cross the boundary to the UI. */
class IdentityError(message: String, val issue: IdentityIssue = IdentityIssue.OTHER) : Exception(message)

private fun URI.values(name: String): List<String> = rawQuery.orEmpty().split('&').mapNotNull {
    if (URLDecoder.decode(it.substringBefore('='), "UTF-8") == name) {
        URLDecoder.decode(it.substringAfter('=', ""), "UTF-8")
    } else null
}

/**
 * A machine invite is only carried by the phone. The Mac that originally
 * requested it must approve it. Never redeem it as the phone's own identity.
 */
class IdentityInvite private constructor(private val code: String) {
    val display get() = code.take(5) + "-" + code.takeLast(5)
    val line get() = "cmux pair $display"

    override fun toString() = "IdentityInvite"

    companion object {
        fun from(text: String): IdentityInvite? {
            if (text.length > 4096) return null
            val input = text.trim()
            val value = if (':' in input) {
                val uri = runCatching { URI(input) }.getOrNull() ?: return null
                if (!uri.scheme.equals("https", true) || uri.rawAuthority?.lowercase() !in
                    setOf("cmux.com", "www.cmux.com") || uri.path.trim('/') != "pair" ||
                    uri.values("c").isNotEmpty()
                ) return null
                uri.values("i").singleOrNull() ?: return null
            } else input
            val normalized = value.uppercase().filterNot { it in "- \u2010\u2011\u2013\u2014" }
                .replace('O', '0').replace('I', '1').replace('L', '1')
            return if (normalized.length == 10 && normalized.all { it in "0123456789ABCDEFGHJKMNPQRSTVWXYZ" }) {
                IdentityInvite(normalized)
            } else null
        }
    }
}

/** Matches the vendored mobile Stack client's public-client OAuth exchange. */
internal object IdentityProtocol {
    const val SUCCESS = "stack-auth-mobile-oauth-url://success"
    const val ERROR = "stack-auth-mobile-oauth-url://error"
    const val STACK = "https://api.stack-auth.com/api/v1"
    private val random = SecureRandom()
    private val base64 = Base64.getUrlEncoder().withoutPadding()

    fun nonce(): String = base64.encodeToString(ByteArray(32).also(random::nextBytes))

    fun challenge(verifier: String): String =
        base64.encodeToString(MessageDigest.getInstance("SHA-256").digest(verifier.toByteArray()))

    fun form(vararg fields: Pair<String, String>): String =
        fields.joinToString("&") { (key, value) -> key + "=" + URLEncoder.encode(value, "UTF-8") }

    fun validEmail(email: String): Boolean {
        val address = email.trim()
        return address.length <= 320 && Regex("""[^\s@]+@[^\s@]+\.[^\s@]+""").matches(address)
    }

    fun emailCode(input: String, nonce: String): String {
        if (!Regex("[0-9A-Za-z]{6}").matches(input) || nonce.isBlank()) {
            throw IdentityError("Enter the six characters in your email.")
        }
        return input.lowercase() + nonce
    }

    fun providerUrl(location: String): String {
        val uri = runCatching { URI(location) }.getOrNull()
        if (uri == null || !uri.scheme.equals("https", true) || uri.host.isNullOrBlank() ||
            uri.rawUserInfo != null || uri.port !in setOf(-1, 443) || uri.rawAuthority.orEmpty().contains('%')
        ) throw IdentityError("The sign-in provider returned an invalid address.")
        return uri.toASCIIString()
    }

    /** Consume a matching terminal response under the caller's session lock.
     * Unrelated, expired and malformed links leave the outstanding request alone. */
    fun callbackCode(raw: String, expectedState: String, ageMs: Long, consume: () -> Unit = {}): String? {
        if (raw.length > 16384 || ageMs !in 0L..600_000L || expectedState.isEmpty()) return null
        val uri = runCatching { URI(raw) }.getOrNull() ?: return null
        if (uri.scheme != "stack-auth-mobile-oauth-url" || uri.rawAuthority !in setOf("success", "error") ||
            !uri.rawPath.isNullOrEmpty() || uri.rawFragment != null
        ) return null
        val state = uri.values("state").singleOrNull() ?: return null
        if (!MessageDigest.isEqual(expectedState.toByteArray(), state.toByteArray())) return null
        val errors = uri.values("error")
        val codes = uri.values("code")
        if (uri.host == "error" || errors.isNotEmpty()) {
            consume()
            // Stack's explicit OAuth cancellation is silent on iOS. Never
            // interpret a denial or a mixed code/error reply as a cancellation.
            if (codes.isEmpty() && errors.singleOrNull().equals("oauth_cancelled", ignoreCase = true)) return null
            throw IdentityError("Couldn’t sign in. Try again.")
        }
        val code = codes.singleOrNull()?.takeIf { it.isNotBlank() } ?: return null
        consume()
        return code
    }

    /** This is a scheduling hint only. The service verifies the token. */
    private fun claims(token: String): JSONObject? = runCatching {
        val parts = token.split('.')
        if (parts.size != 3) return null
        val encoded = parts[1].replace('-', '+').replace('_', '/')
        JSONObject(String(Base64.getDecoder().decode(encoded), Charsets.UTF_8))
    }.getOrNull()

    /** Mobile service's AccessTokenExpiry shortcut has a strict 60 second margin. */
    fun usable(token: String, nowSeconds: Long, margin: Int = 60): Boolean {
        val expiry = (claims(token)?.opt("exp") as? Number)?.toDouble() ?: return false
        return expiry.isFinite() && expiry - nowSeconds > margin
    }

    /** Stack's proactive freshness policy is a separate decision. */
    fun freshEnough(token: String, nowSeconds: Long, lead: Int): Boolean {
        val payload = claims(token) ?: return false
        val expiry = (payload.opt("exp") as? Number)?.toDouble() ?: return false
        val issued = (payload.opt("iat") as? Number)?.toDouble()
        val halfLifetime = if (issued != null && expiry > issued) (expiry - issued) / 2 else lead.toDouble()
        return expiry.isFinite() && expiry - nowSeconds > minOf(lead.toDouble(), halfLifetime).coerceAtLeast(20.0)
    }

    enum class TokenRead { RETURN, RETURN_AND_REFRESH, REFRESH, FORCE }

    fun tokenRead(
        token: String, nowSeconds: Long, lead: Int, force: Boolean, rejected: String?,
    ): TokenRead = when {
        force || token == rejected -> TokenRead.FORCE
        rejected != null -> if (usable(token, nowSeconds, 0)) TokenRead.RETURN else TokenRead.FORCE
        freshEnough(token, nowSeconds, lead) -> TokenRead.RETURN
        usable(token, nowSeconds) -> TokenRead.RETURN_AND_REFRESH
        else -> TokenRead.REFRESH
    }

    fun mayReuseAfterFailure(token: String, nowSeconds: Long, read: TokenRead) =
        read != TokenRead.FORCE && usable(token, nowSeconds, 0)

    /** Mirror the SDK's Retry-After cap and per-client jitter when the service supplies no delay. */
    fun refreshDelayMs(header: String?, streak: Int, now: Long = System.currentTimeMillis()): Long {
        val raw = header.orEmpty().trim()
        val seconds = raw.toDoubleOrNull()?.takeIf { it.isFinite() && it >= 0 } ?: runCatching {
            val date = ZonedDateTime.parse(raw, DateTimeFormatter.RFC_1123_DATE_TIME)
            (date.toInstant().toEpochMilli() - now) / 1000.0
        }.getOrNull()
        if (seconds != null) return (seconds.coerceIn(1.0, 600.0) * 1000).toLong()
        val backoff = minOf(300_000L, 5000L shl (streak - 1).coerceIn(0, 6))
        return Random.nextLong(backoff / 2, backoff + 1)
    }

    /** A client configuration error or transient failure preserves the refresh token. */
    fun revoked(status: Int, error: String?, code: String?): Boolean {
        if (status != 400 && status != 401) return false
        val kind = code.orEmpty().uppercase()
        if ("REFRESH_TOKEN" !in kind && listOf("PROJECT", "CLIENT", "PUBLISHABLE", "API_KEY").any { it in kind }) {
            return false
        }
        return error !in setOf("invalid_client", "invalid_request", "unauthorized_client", "unsupported_grant_type", "invalid_scope")
    }
}
