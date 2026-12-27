package dev.cmux.android

import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class ServiceDiagnosticsTest {
    private val marker = AccountPreferencePolicy.marker("owner", false, "login")
    private val build = DiagnosticBuild("0.1", 42, 35, debug = true, emulator = true, relayOnly = true, blockUdp = true)
    private val incident = ResolvedConnectivityIncident(70_000, 30_000)
    private fun account(team: Boolean = true) = JSONObject()
        .put("id", "owner").put("sessionId", "login").put("diagnosticTeam", team)
    private fun reply(json: JSONObject, status: Int = 200) = IdentityReply(status, json, null)

    @Test fun verifiedTeamMembershipNeverComesFromTheDisplayNameOrReviewContent() {
        fun user(email: String) = JSONObject().put("primary_email", email).put("primary_email_verified", true)
        listOf("cmux.com", "manaflow.ai", "ops.Manaflow.COM").forEach {
            assertTrue(diagnosticTeamAccount(user("test@$it")))
        }
        listOf("almostcmux.com", "cmux.com.example", "a..cmux.com", "@cmux.com").forEach {
            assertFalse(diagnosticTeamAccount(user("test@$it")))
        }
        assertFalse(diagnosticTeamAccount(user("test@cmux.com").put("primary_email_verified", "true")))
        assertFalse(diagnosticTeamAccount(user("test@example.test").put("display_name", "team@cmux.com")))
        assertFalse(diagnosticTeamAccount(user("test@cmux.com")
            .put("client_read_only_metadata", JSONObject().put("cmuxReviewDemoContent", true))))
    }

    @Test fun relayScopeIncludesLoginTeamAndDemoMode() {
        val relay = DiagnosticRelay()
        relay.record(account(), "first", false)
        assertEquals(false, relay.read(account(), "first"))
        assertNull(relay.read(account(), "second"))
        assertNull(relay.read(account().put("sessionId", "later"), "first"))
        assertNull(relay.read(account().put("id", "other"), "first"))
        assertNull(relay.read(account().put("demo", true), "first"))
        relay.record(account(), "first", null)
        assertNull(relay.read(account(), "first"))
    }

    @Test fun healthRequestCarriesNoAccountOrBuildHeaders() {
        val req = diagnosticHealthRequest("https://mobile.example.test")
        assertEquals("GET", req.method)
        assertEquals("/v1/health", req.url.encodedPath)
        assertEquals(setOf("Cache-Control"), req.headers.names())
        assertEquals("no-store", req.header("Cache-Control"))
        assertNull(req.body)
    }

    @Test fun onlyTeamChecksHealthAndNoOneChecksIceTwice() = runBlocking {
        for (team in listOf(true, false)) {
            val paths = mutableListOf<String>()
            val service = ServiceDiagnostics(account(team), marker, { true }, { paths += "health"; false }) { path, body ->
                paths += path
                assertNull(body)
                reply(JSONObject().put("granted", false))
            }
            assertEquals(ServiceChecks(false, true, if (team) false else null), service.runChecks(true))
            assertEquals((if (team) listOf("health") else emptyList()) + "/v1/diagnostics/timeline", paths)
        }
    }

    @Test fun malformedOrDeniedGrantsNeverEnableTheTimeline() = runBlocking {
        for (response in listOf(reply(JSONObject().put("granted", "true")), reply(JSONObject().put("granted", true), 403))) {
            val service = ServiceDiagnostics(account(false), marker, { true }, { error("health") }) { _, _ -> response }
            assertNull(service.runChecks(null).timelineGranted)
        }
    }

    @Test fun requestsFailClosedForStaleOrReviewSessionsAndWithdrawnConsent() = runBlocking {
        for (login in listOf(account().put("demo", true), account().put("sessionId", "other"), account())) {
            val service = ServiceDiagnostics(login, marker, { false }, { error("health") }) { _, _ -> error("mobile") }
            assertTrue(runCatching { service.runChecks(null) }.exceptionOrNull() is IdentityError)
            assertTrue(runCatching { service.report(true, incident, "mac", build) }.exceptionOrNull() is IdentityError)
        }
        var valid = true
        val stale = ServiceDiagnostics(account(), marker, { valid }, { valid = false; true }) { _, _ -> error("mobile") }
        assertTrue(runCatching { stale.runChecks(true) }.exceptionOrNull() is IdentityError)
    }

    @Test fun requireBothExplicitConsentAndVerifiedTeamEvenWithTimelineAccess() = runBlocking {
        for (team in listOf(false, true)) {
            val service = ServiceDiagnostics(account(team), marker, { true }, { true }) { path, body ->
                assertEquals("/v1/diagnostics/timeline", path)
                assertNull(body)
                reply(JSONObject().put("granted", true))
            }
            assertEquals(true, service.runChecks(false).timelineGranted)
            assertTrue(runCatching { service.report(!team, incident, "mac", build) }.exceptionOrNull() is IdentityError)
        }
    }

    @Test fun onlyResolvedIncidentsUseTheReportRouteAndNeverCopyFreeTextOrAccountFields() = runBlocking {
        var submissions = 0
        val service = ServiceDiagnostics(account().put("name", "excluded"), marker, { true }, { error("health") }) { path, body ->
            submissions++
            assertEquals("/v1/diagnostics/connectivity-incidents", path)
            val json = requireNotNull(body)
            assertEquals(setOf("id", "kind", "state", "startedAt", "observedAt", "durationMs", "mac", "app",
                "device", "simulations"), json.keys().asSequence().toSet())
            assertEquals("resolved", json.getString("state"))
            assertEquals("mac_unreachable", json.getString("kind"))
            assertEquals("1970-01-01T00:00:40Z", json.getString("startedAt"))
            assertEquals(incident.body("mac", build).getString("id"), json.getString("id"))
            assertEquals(setOf("id"), json.getJSONObject("mac").keys().asSequence().toSet())
            assertEquals("Debug", json.getJSONObject("app").getString("config"))
            assertTrue(json.getJSONObject("app").getBoolean("simulator"))
            assertEquals("relay_only", json.getJSONArray("simulations").getString(0))
            assertEquals("block_udp", json.getJSONArray("simulations").getString(1))
            assertFalse(json.toString().contains("excluded"))
            reply(JSONObject().put("accepted", true).put("route", "test").put("note", "mac_asleep"), 202)
        }
        assertFalse(service.report(true, incident, "mac", build))
        assertEquals(1, submissions)
    }

    @Test fun malformedResponseOrLateReplyDoesNotClaimSuccess() = runBlocking {
        var valid = true
        val service = ServiceDiagnostics(account(), marker, { valid }, { true }) { _, _ ->
            valid = false
            reply(JSONObject().put("accepted", true).put("route", "team"), 202)
        }
        assertTrue(runCatching { service.report(true, incident, "mac", build) }.exceptionOrNull() is IdentityError)
        val bad = ServiceDiagnostics(account(), marker, { true }, { true }) { _, _ ->
            reply(JSONObject().put("accepted", "true").put("route", "team"), 202)
        }
        assertTrue(runCatching { bad.report(true, incident, "mac", build) }.exceptionOrNull() is IdentityError)
        assertTrue(runCatching { bad.report(true, incident, "not a mac", build) }.exceptionOrNull() is IdentityError)
    }
}
