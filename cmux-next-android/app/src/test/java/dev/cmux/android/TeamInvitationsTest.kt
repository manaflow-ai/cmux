package dev.cmux.android

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Test

/** Fake post handler only. These tests never send an invitation. */
class TeamInvitationsTest {
    @Test fun liveEmailAcceptsEmptySuccessAndNeverRequestsALink() = runBlocking {
        for (status in listOf(200, 201, 204)) {
            var posts = 0
            val invitations = TeamInvitations { path, body ->
                posts++
                assertEquals("/v1/teams/selected-team/invites", path)
                assertEquals(1, requireNotNull(body).length())
                assertEquals("member@example.org", body.getString("email"))
                IdentityReply(status, JSONObject(), null)
            }
            invitations.send("selected-team", "  member@example.org  ")
            assertEquals(1, posts)
        }
    }

    @Test fun linkRequestOmitsBodyAndAcceptsTheUrlAlone() = runBlocking {
        val url = "https://example.org/invite?code=sample"
        val invitations = TeamInvitations { path, body ->
            assertEquals("/v1/teams/other-team/invites", path)
            assertNull(body)
            IdentityReply(200, JSONObject().put("url", url), null)
        }
        assertEquals(url, invitations.link("other-team"))
    }

    @Test fun linkRequires200AndASafeHttpsUrl() {
        for ((status, raw) in listOf(
            201 to "https://example.org/invite",
            200 to null,
            200 to 13,
            200 to "http://example.org/?code=discard",
            200 to "https://user@example.org/?code=discard",
            200 to "https://example.org:9999/?code=discard",
            200 to "file:///discard",
            200 to "invalid address",
        )) {
            val invitations = TeamInvitations { _, _ -> IdentityReply(status, JSONObject().put("url", raw), null) }
            val error = assertThrows(IdentityError::class.java) {
                runBlocking { invitations.link("team") }
            }
            assertFalse(error.message.orEmpty().contains("discard"))
        }
    }

    @Test fun invalidDestinationNeverIssuesEitherRequest() {
        val invitations = TeamInvitations { _, _ -> error("unexpected POST") }
        for (team in listOf("personal-owner", "team/path", "", "team?override", "a".repeat(129))) {
            assertThrows(IdentityError::class.java) {
                runBlocking { invitations.send(team, "member@example.org") }
            }
            assertThrows(IdentityError::class.java) { runBlocking { invitations.link(team) } }
        }
        for (email in listOf("", "invalid", "a".repeat(320) + "@example.org")) {
            assertThrows(IdentityError::class.java) { runBlocking { invitations.send("team", email) } }
        }
    }

    @Test fun refusedEmailNeverFallsBackToAnUntargetedInvitation() {
        for (status in listOf(400, 401, 403, 429, 503)) {
            var posts = 0
            val invitations = TeamInvitations { _, body ->
                posts++
                requireNotNull(body)
                IdentityReply(status, JSONObject().put("url", "https://example.org/invite"), null)
            }
            assertThrows(IdentityError::class.java) {
                runBlocking { invitations.send("team", "member@example.org") }
            }
            assertEquals(1, posts)
        }
    }

    @Test fun cancelledRequestAndRetiredLoginCannotReturnAnInvitation() {
        val cancelled = TeamInvitations { _, _ -> throw CancellationException() }
        assertThrows(CancellationException::class.java) {
            runBlocking { cancelled.send("team", "member@example.org") }
        }
        val retired = TeamInvitations { _, _ -> throw IdentityError("Sign in again.") }
        assertThrows(IdentityError::class.java) { runBlocking { retired.link("team") } }
    }
}
