package dev.cmux.android

import java.util.Base64
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class IdentityProtocolTest {
    @Test
    fun codeUsesLowercasePrefixAndPreservesOpaqueNonce() {
        assertEquals("fwt88n-Opaque", IdentityProtocol.emailCode("FWT88N", "-Opaque"))
        for (input in listOf("", "ABCDE", "ABCDEFG", "éABCDE", "ABC-12")) {
            assertThrows(IdentityError::class.java) { IdentityProtocol.emailCode(input, "opaque") }
        }
    }

    @Test
    fun pkceMeetsRfc7636AppendixB() {
        val verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
        assertEquals("E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM", IdentityProtocol.challenge(verifier))
        val nonce = IdentityProtocol.nonce()
        assertTrue(Regex("[A-Za-z0-9_-]{43}").matches(nonce))
        assertNotEquals(nonce, IdentityProtocol.nonce())
        assertEquals("code=a%2Bb%3Dc%26d", IdentityProtocol.form("code" to "a+b=c&d"))
    }

    @Test
    fun callbackIsBoundToStateRedirectAndLifetime() {
        val ok = IdentityProtocol.SUCCESS + "?state=expected&code=hello%2Bworld"
        assertEquals("hello+world", IdentityProtocol.callbackCode(ok, "expected", 0))
        assertNull(IdentityProtocol.callbackCode(ok, "different", 0))
        assertNull(IdentityProtocol.callbackCode(ok, "expected", 600_001))
        assertNull(IdentityProtocol.callbackCode(ok, "expected", -1))
        for (bad in listOf(
            "$ok&state=expected", "$ok&code=again", "$ok#fragment",
            ok.replace("success", "success:123"), ok.replace("success", "acct@success"),
            ok.replace("success", "success/path"), ok.replace("success", "success.invalid"),
            ok.replace("stack-auth-mobile-oauth-url", "https"), ok.replace("%2B", "%XX"),
        )) assertNull(IdentityProtocol.callbackCode(bad, "expected", 1000))
        val failure = assertThrows(IdentityError::class.java) {
            IdentityProtocol.callbackCode(IdentityProtocol.ERROR + "?state=expected&error=privatePayload", "expected", 0)
        }
        assertFalse(failure.message.orEmpty().contains("privatePayload"))
    }

    @Test fun explicitProviderCancellationIsSilentAndRetiresTheAttempt() {
        for (host in listOf(IdentityProtocol.SUCCESS, IdentityProtocol.ERROR)) {
            var consumed = 0
            for (reason in listOf("oauth_cancelled", "OAUTH_CANCELLED")) {
                val link = "$host?state=expected&error=$reason&error_description=ignored"
                assertNull(IdentityProtocol.callbackCode(link, "expected", 0) { consumed++ })
            }
            assertEquals(2, consumed)
        }
    }

    @Test fun onlyTheMatchingProviderReturnCanRetireAnAttempt() {
        var consumed = 0
        val cancel = IdentityProtocol.ERROR + "?state=expected&error=oauth_cancelled"
        assertNull(IdentityProtocol.callbackCode(cancel, "other", 0) { consumed++ })
        assertNull(IdentityProtocol.callbackCode(cancel, "expected", 600_001) { consumed++ })
        assertNull(IdentityProtocol.callbackCode("$cancel&state=expected", "expected", 0) { consumed++ })
        assertNull(IdentityProtocol.callbackCode("$cancel#other", "expected", 0) { consumed++ })
        assertEquals(0, consumed)
        val success = IdentityProtocol.SUCCESS + "?state=expected&code=sample"
        assertEquals("sample", IdentityProtocol.callbackCode(success, "expected", 1) { consumed++ })
        assertEquals(1, consumed)
    }

    @Test fun providerDenialsAndAmbiguousResponsesRetireTheAttemptWithASafeError() {
        val failure = IdentityProtocol.ERROR + "?state=expected&error_description=ignored"
        val errors = listOf("", "&error=access_denied", "&error=oauth_cancelled&code=sample",
            "&error=oauth_cancelled&error=another")
        var consumed = 0
        for (query in errors) {
            val error = assertThrows(IdentityError::class.java) {
                IdentityProtocol.callbackCode(failure + query, "expected", 0) { consumed++ }
            }
            assertEquals("Couldn’t sign in. Try again.", error.message)
        }
        assertEquals(errors.size, consumed)
    }

    @Test
    fun browserDestinationUsesHttpsWithoutEmbeddedCredentials() {
        val target = "https://provider.example/authorize?client=mobile"
        assertEquals(target, IdentityProtocol.providerUrl(target))
        for (bad in listOf(
            "http://provider.example/", "https://user@provider.example", "https://provider.example:9000/",
            "intent://provider", "https://provider%40bad.example", "https://provider.example\\@bad.example",
        )) assertThrows(IdentityError::class.java) { IdentityProtocol.providerUrl(bad) }
    }

    @Test
    fun launchChecksExpiryWithoutTreatingItAsAuthorization() {
        fun token(json: String) = "header." + Base64.getUrlEncoder().withoutPadding().encodeToString(json.toByteArray()) + ".tail"
        assertTrue(IdentityProtocol.usable(token("""{"exp":161}"""), 100))
        assertFalse(IdentityProtocol.usable(token("""{"exp":160}"""), 100))
        assertFalse(IdentityProtocol.usable(token("""{"exp":"160"}"""), 1))
        assertFalse(IdentityProtocol.usable(token("{}"), 1))
        assertFalse(IdentityProtocol.usable("missing", 1))
        assertFalse(IdentityProtocol.usable("bad.%.token", 1))
    }

    @Test
    fun transientAndClientErrorsKeepTheSession() {
        for (status in listOf(403, 429, 500, 502, 503)) assertFalse(IdentityProtocol.revoked(status, null, null))
        assertFalse(IdentityProtocol.revoked(400, "invalid_client", null))
        assertFalse(IdentityProtocol.revoked(401, null, "PUBLISHABLE_CLIENT_KEY_INVALID"))
        assertTrue(IdentityProtocol.revoked(400, "invalid_grant", null))
        assertTrue(IdentityProtocol.revoked(401, null, "REFRESH_TOKEN_REJECTED"))
    }

    @Test
    fun machineInviteNeverBecomesAnAccountOrPhoneCredential() {
        val invite = IdentityInvite.from("https://www.cmux.com/pair?i=abcde-oIl23")!!
        assertEquals("ABCDE-01123", invite.display)
        assertEquals("cmux pair ABCDE-01123", invite.line)
        assertEquals("IdentityInvite", invite.toString())
        for (bad in listOf(
            "https://cmux.com/pair?c=ABCD1234", "https://cmux.com/pair?i=ABCDE12345&c=1",
            "https://cmux.com/pair?i=ABCDE12345&i=ABCDE12345",
            "https://cmux.com/pair?i=ABCD1234", "http://cmux.com/pair?i=ABCDE12345",
            "https://cmux.com:443/pair?i=ABCDE12345", "https://user@cmux.com/pair?i=ABCDE12345",
            "https://cmux.com.bad.example/pair?i=ABCDE12345", "ABCDE-1234U", "ABCD1234",
        )) assertNull(IdentityInvite.from(bad))
    }

    @Test fun doNotRefreshShortLivedTokensImmediately() {
        fun token(json: String) = "h." + Base64.getUrlEncoder().withoutPadding().encodeToString(json.toByteArray()) + ".t"
        val short = token("""{"exp":180,"iat":100}""")
        assertTrue(IdentityProtocol.freshEnough(short, 139, 120))
        assertFalse(IdentityProtocol.freshEnough(short, 140, 120))
        val shortest = token("""{"exp":130,"iat":100}""")
        assertFalse(IdentityProtocol.freshEnough(shortest, 110, 120))
    }

    @Test fun retryHintsAreBoundedAndAStreakBacksOff() {
        assertEquals(1_000L, IdentityProtocol.refreshDelayMs("0", 1))
        assertEquals(600_000L, IdentityProtocol.refreshDelayMs("10000", 1))
        assertEquals(90_000L, IdentityProtocol.refreshDelayMs("Thu, 01 Jan 1970 00:01:30 GMT", 1, 0))
        assertTrue(IdentityProtocol.refreshDelayMs(null, 1) in 2500L..5000L)
        assertTrue(IdentityProtocol.refreshDelayMs("bad gateway", 7) in 150_000L..300_000L)
    }

    @Test fun emailCanBeTrimmedButCannotContainWhitespaceOrAnExtraAt() {
        assertTrue(IdentityProtocol.validEmail(" phone+test@example.org "))
        assertFalse(IdentityProtocol.validEmail("user@@example.org"))
        assertFalse(IdentityProtocol.validEmail("u ser@example.org"))
        assertFalse(IdentityProtocol.validEmail("user@example"))
        assertFalse(IdentityProtocol.validEmail("a".repeat(320) + "@example.org"))
    }

    @Test fun launchCanReuseImmediatelyWhileTheSdkRefreshesInBackground() {
        fun jwt(exp: Int) = "h." + Base64.getUrlEncoder().withoutPadding()
            .encodeToString("""{"iat":9700,"exp":$exp}""".toByteArray()) + ".s"
        fun read(exp: Int) = IdentityProtocol.tokenRead(jwt(exp), 10_000, 90, force = false, rejected = null)
        assertEquals(IdentityProtocol.TokenRead.RETURN, read(10_600))
        assertEquals(IdentityProtocol.TokenRead.RETURN_AND_REFRESH, read(10_061))
        assertEquals(IdentityProtocol.TokenRead.REFRESH, read(10_060))
        assertEquals(IdentityProtocol.TokenRead.REFRESH, read(10_059))
        assertEquals(IdentityProtocol.TokenRead.REFRESH, read(9_000))
        assertFalse(IdentityProtocol.usable(jwt(10_060), 10_000))
        assertTrue(IdentityProtocol.usable(jwt(10_061), 10_000))
    }

    @Test fun aForcedRefreshNeverFallsBackToTheTokenTheServiceRefused() {
        val token = "h." + Base64.getUrlEncoder().withoutPadding().encodeToString("""{"exp":150}""".toByteArray()) + ".s"
        val forced = IdentityProtocol.tokenRead(token, 100, 90, force = false, rejected = token)
        assertEquals(IdentityProtocol.TokenRead.FORCE, forced)
        assertFalse(IdentityProtocol.mayReuseAfterFailure(token, 100, forced))
        assertEquals(IdentityProtocol.TokenRead.FORCE, IdentityProtocol.tokenRead(token, 100, 90, true, null))
        assertEquals(IdentityProtocol.TokenRead.RETURN, IdentityProtocol.tokenRead(token, 100, 90, false, "older"))
        assertTrue(IdentityProtocol.mayReuseAfterFailure(token, 149, IdentityProtocol.TokenRead.REFRESH))
        assertFalse(IdentityProtocol.mayReuseAfterFailure(token, 150, IdentityProtocol.TokenRead.REFRESH))
    }
}
