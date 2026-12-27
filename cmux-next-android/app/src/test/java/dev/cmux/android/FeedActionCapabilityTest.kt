package dev.cmux.android

import org.junit.Assert.*
import org.junit.Test

class FeedActionCapabilityTest {
    @Test fun capabilityIsSingleUseAndCarriesOnlyTheSignedEventAndReducerAction() {
        val nonce = checkNotNull(FeedActionCapability.issue("feed-event-1", FeedAction.ALLOW,
            scope = "account-1|session-1|team-1", now = 1000L))
        assertEquals(FeedActionLaunch("feed-event-1", FeedAction.ALLOW, "account-1|session-1|team-1"),
            FeedActionCapability.consume(nonce, expectedScope = "account-1|session-1|team-1", now = 1001L))
        assertNull(FeedActionCapability.consume(nonce, now = 1002L))
    }

    @Test fun capabilityExpiresAndRejectsUnsupportedOrMalformedValues() {
        val nonce = checkNotNull(FeedActionCapability.issue("feed-event-2", FeedAction.DENY,
            scope = "account-1|session-1|team-1", now = 1000L))
        assertNull(FeedActionCapability.consume(nonce, now = 10 * 60 * 1000L + 1001L))
        assertNull(FeedActionCapability.issue("feed-event/2", FeedAction.ALLOW, "account-1|session-1|team-1", now = 1000L))
        assertNull(FeedActionCapability.issue("feed-event-2", FeedAction.OPEN, "account-1|session-1|team-1", now = 1000L))
        assertNull(FeedActionCapability.issue("feed-event-2", FeedAction.ALLOW, "account-1", now = 1000L))
        assertNull(FeedActionCapability.issue("feed-event-2", FeedAction.ALLOW, "account-1|session-1|team-1|extra", now = 1000L))
    }

    @Test fun capabilityBindsToTheIssuingAccountAndTeam() {
        val nonce = checkNotNull(FeedActionCapability.issue("feed-event-3", FeedAction.ALLOW,
            scope = "account-1|session-1|team-1", now = 1000L))
        assertNull(FeedActionCapability.consume(nonce, expectedScope = "account-2|session-1|team-1", now = 1001L))

        val second = checkNotNull(FeedActionCapability.issue("feed-event-4", FeedAction.DENY,
            scope = "account-1|session-1|team-1", now = 1000L))
        assertNull(FeedActionCapability.consume(second, expectedScope = "account-1|session-1|team-2", now = 1001L))
    }

    @Test fun loginAndTeamTransitionsInvalidateOutstandingCapabilities() {
        val team = checkNotNull(FeedActionCapability.issue("feed-event-5", FeedAction.ALLOW,
            scope = "account-3|session-3|team-3", now = 1000L))
        FeedActionCapability.invalidateTeam("team-3")
        assertNull(FeedActionCapability.consume(team, expectedScope = "account-3|session-3|team-3", now = 1001L))

        val login = checkNotNull(FeedActionCapability.issue("feed-event-6", FeedAction.DENY,
            scope = "account-3|session-3|team-4", now = 1000L))
        FeedActionCapability.invalidateAll()
        assertNull(FeedActionCapability.consume(login, expectedScope = "account-3|session-3|team-4", now = 1001L))
    }

    @Test fun questionAnswerCapabilitiesBindAnIndexAndRemainSingleUse() {
        val nonce = checkNotNull(FeedActionCapability.issueAnswer(
            "feed-question-1", index = 2, scope = "account-4|session-4|team-4", now = 1000L,
        ))
        assertEquals(
            FeedActionLaunch("feed-question-1", FeedAction.ANSWER, "account-4|session-4|team-4", FeedAnswerSpec(2)),
            FeedActionCapability.consume(nonce, expectedScope = "account-4|session-4|team-4", now = 1001L),
        )
        assertNull(FeedActionCapability.consume(nonce, expectedScope = "account-4|session-4|team-4", now = 1002L))
        assertNull(FeedActionCapability.issueAnswer("feed-question-1", index = 4,
            scope = "account-4|session-4|team-4", now = 1000L))
    }
}
