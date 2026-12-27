package dev.cmux.android

import java.security.KeyPair
import java.security.KeyPairGenerator
import java.security.spec.ECGenParameterSpec
import java.security.spec.ECPrivateKeySpec
import java.security.interfaces.ECPublicKey
import java.math.BigInteger
import java.security.KeyFactory
import java.io.File
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class NotificationTrustTest {
    private fun key(): KeyPair = KeyPairGenerator.getInstance("EC").run {
        initialize(ECGenParameterSpec("secp256r1"))
        generateKeyPair()
    }

    private val identity = key()
    private val recipient = key()
    private val box = key()
    private val mac = "mac-1"
    private val phone = "phone-1"
    private val event = "p-1"
    private val statement = testApprovalBytes("cmux-mobile-mac-box-v1", listOf(mac, PairProof.point(box)))
    private val verified = NotificationBox(PairProof.point(box), PairProof.hex(PairProof.sign(identity, statement)))
    private val trust = NotificationTrust(mac, phone, PairProof.point(identity), verified, recipient)

    private fun notice(content: JSONObject = JSONObject(), eventId: String = event): JSONObject {
        val payload = JSONObject().put("kind", "chief").put("v", 2).put("eventId", eventId)
            .put("mac", mac).put("conversationId", "thread").put("postedAt", 1000L).put("body", "A reply.")
        for (name in content.keys()) payload.put(name, content.get(name))
        val context = testApprovalBytes("cmux-mobile-push-seal-v1", listOf(mac, phone, eventId))
        val sealed = PushSeal.seal(payload.toString().toByteArray(), PairProof.point(recipient), context)
        val message = testApprovalBytes("cmux-mobile-push-v1", listOf(mac, phone, eventId, sealed))
        return JSONObject().put("cmuxMobile", JSONObject().put("v", 3).put("mac", mac)
            .put("eventId", eventId).put("kind", "chief").put("box", sealed)
            .put("sig", PairProof.hex(PairProof.sign(identity, message))))
    }

    @Test fun envelopeAndOptionalPreviewSwitchCanNeverOverrideTheSignedDestination() {
        val info = notice()
        info.getJSONObject("cmuxMobile").put("conversationId", "other").put("body", "forged")
            .put("previews", false).put("postedAt", 4000)
        val result = checkNotNull(trust.open(info, ::testApprovalBytes))
        assertEquals("conversation" to "thread", result.target)
        assertEquals("A reply.", result.body)
        assertFalse(result.previews)
        assertTrue(result.fresh(1900))
        assertFalse(result.fresh(1901))
        assertTrue(result.fresh(999))
        // An absent optional timestamp is accepted, a malformed wire value is not.
        assertNull(trust.open(notice(JSONObject().put("postedAt", "1000")), ::testApprovalBytes))
    }

    @Test fun rejectedEnvelopeCannotFallBackToUnsealedContent() {
        for ((name, value) in mapOf("v" to 2, "sig" to "00".repeat(64), "box" to "AQ", "mac" to "other",
            "kind" to "permission", "eventId" to "p-2")) {
            val info = notice()
            info.getJSONObject("cmuxMobile").put(name, value).put("body", "Do not use")
            assertNull(trust.open(info, ::testApprovalBytes))
        }
        for ((name, value) in mapOf("v" to 3, "mac" to "other", "eventId" to "p-2", "kind" to "permission")) {
            assertNull(trust.open(notice(JSONObject().put(name, value)), ::testApprovalBytes))
        }
        val wrong = NotificationTrust(mac, "other-phone", PairProof.point(identity), verified, recipient)
        assertNull(wrong.open(notice(), ::testApprovalBytes))
        val foreign = NotificationTrust(mac, phone, PairProof.point(identity), verified, key())
        assertNull(foreign.open(notice(), ::testApprovalBytes))
    }

    @Test fun pairingAuthenticatesEachPublicKeyInItsOwnDomain() {
        val args = notificationProof(PairProof.point(recipient), identity, mac, phone, ::testApprovalBytes)
        val signature = args.getValue("pushKeySignature")
        val fields = listOf(mac, phone, args.getValue("pushKey"))
        assertTrue(PushSeal.verify(PairProof.point(identity), signature, testApprovalBytes("cmux-mobile-push-key-v1", fields)))
        assertFalse(PushSeal.verify(PairProof.point(identity), signature, testApprovalBytes("cmux-mobile-push-v1", fields)))
        assertTrue(verified.verify(mac, PairProof.point(identity), ::testApprovalBytes))
        assertFalse(verified.verify("another", PairProof.point(identity), ::testApprovalBytes))
        assertFalse(verified.verify(mac, PairProof.point(key()), ::testApprovalBytes))
        assertNull(NotificationBox.verified(JSONObject(), mac, PairProof.point(identity), ::testApprovalBytes))
    }

    @Test fun sharedIosAndMacSealFixtureOpensWithTheExpectedKindAndNoUnsignedButtons() {
        val file = generateSequence(File(System.getProperty("user.dir"))) { it.parentFile }
            .map { it.resolve("cmux-next-ios/rust/crates/cmux-mobile-host/tests/fixtures/seal-vectors.json") }
            .first { it.isFile }
        val v = JSONObject(file.readText())
        val pub = PushSeal.publicKey(v.getString("phonePushKey")) as ECPublicKey
        val scalar = BigInteger(v.getString("phonePushScalar"), 16)
        val pair = KeyPair(pub, KeyFactory.getInstance("EC").generatePrivate(ECPrivateKeySpec(scalar, pub.params)))
        val source = v.getString("mac")
        val identity = v.getString("macIdentityKey")
        val trusted = checkNotNull(NotificationBox.verified(v, source, identity, ::testApprovalBytes))
        val push = v.getJSONObject("push")
        val verified = NotificationTrust(source, v.getString("phone"), identity, trusted, pair)
        val envelope = JSONObject().put("v", 3).put("kind", "question").put("mac", source)
            .put("eventId", push.getString("eventId")).put("box", push.getString("box")).put("sig", push.getString("signature"))
        val opened = checkNotNull(verified.open(JSONObject().put("cmuxMobile", envelope), ::testApprovalBytes))
        assertEquals(NoticeKind.QUESTION, opened.kind)
        assertEquals("Which branch?", opened.body)
        assertNull(opened.target)
        assertNull(opened.postedAt)
        assertTrue(opened.fresh(1000))
    }

    @Test fun replyRequiresSameShownMessageAndStrictByteAndTimeBounds() {
        val title = "Chief replied"
        assertTrue(noticeReplyMatches(10, 900010, title, "Original", title, "Original"))
        assertFalse(noticeReplyMatches(10, 900011, title, "Original", title, "Original"))
        assertFalse(noticeReplyMatches(10, 9, title, "Original", title, "Original"))
        assertFalse(noticeReplyMatches(10, 200, title, "Original", title, "Replaced"))
        assertFalse(noticeReplyMatches(10, 200, title, "Original", null, null))
        assertEquals("Done", noticeReplyText(" Done\n"))
        assertNull(noticeReplyText(" "))
        assertNull(noticeReplyText("msg\u0000x"))
        assertEquals(4096, noticeReplyText("🙂".repeat(1024))?.toByteArray()?.size)
        assertNull(noticeReplyText("🙂".repeat(1025)))
    }

    @Test fun terminalRemoteReplyRequiresACompletedAgentTurnAndSessionBinding() {
        val completed = FeedPost(
            "term-mac-1-event", "Mac", "Project", "7", "Claude",
            AgentRow("term-mac-1-event", AgentRowKind.RESPONSE, "Finished"), 1000L,
            terminal = true, sourceMac = "mac-1", agentSession = "session-1", replyable = true,
        )
        assertTrue(terminalReplyEligible(completed))
        assertFalse(terminalReplyEligible(completed.copy(replyable = false)))
        assertTrue(terminalReplyEligible(completed.copy(name = "Terminal", agentSession = null)))
        assertFalse(terminalReplyEligible(completed.copy(agentSession = null, replyable = false)))
        assertFalse(terminalReplyEligible(completed.copy(needsInput = true)))
        assertFalse(terminalReplyEligible(completed.copy(row = completed.row.copy(resolved = "Answered"))))
    }

    @Test fun terminalNotificationReplyBindsTheOpaqueRowToOneNumericLedgerId() {
        assertEquals(42L, terminalNotificationId("term-mac-1-42", "mac-1"))
        assertEquals(0L, terminalNotificationId("term-mac-1-0", "mac-1"))
        assertNull(terminalNotificationId("term-mac-1-42", "mac-2"))
        assertNull(terminalNotificationId("term-mac-1--1", "mac-1"))
        assertNull(terminalNotificationId("term-mac-1-n42", "mac-1"))
    }

    @Test fun terminalAgentWithoutSessionOrTabTargetsSignedFeedEvent() {
        val envelope = notice(JSONObject()
            .put("kind", "question")
            .put("notificationId", "42")
            .put("questions", org.json.JSONArray())
        )
        envelope.getJSONObject("cmuxMobile").put("kind", "question")
        val opened = checkNotNull(trust.open(envelope, ::testApprovalBytes))
        assertTrue(opened.terminalAgent)
        assertEquals("feed" to event, opened.target)
        assertNull(noticeActionDestination(opened))
    }

    @Test fun signedQuestionActionOnlyOpensFeedAndNeverCarriesApproval() {
        val envelope = notice(JSONObject().put("kind", "question").put("sessionId", "session-1"))
        envelope.getJSONObject("cmuxMobile").put("kind", "question")
        val opened = checkNotNull(trust.open(envelope, ::testApprovalBytes))
        assertEquals("feed" to event, noticeActionDestination(opened))
        assertEquals("session" to "session-1", opened.target)
    }

    @Test fun feedRequestEventWithoutSessionTargetsFeedAndHasNoAction() {
        val id = "feed-held-pr-1"
        val envelope = notice(JSONObject().put("kind", "question"), eventId = id)
        envelope.getJSONObject("cmuxMobile").put("kind", "question")
        val opened = checkNotNull(trust.open(envelope, ::testApprovalBytes))
        assertEquals("feed" to id, opened.target)
        assertNull(noticeActionDestination(opened))
    }

    @Test fun questionWithChoicesIsNotMisclassifiedAsTerminalAgent() {
        val envelope = notice(JSONObject()
            .put("kind", "question")
            .put("notificationId", "42")
            .put("tabId", "s7")
            .put("questions", org.json.JSONArray().put(JSONObject().put("question", "Choose")))
        )
        envelope.getJSONObject("cmuxMobile").put("kind", "question")
        val opened = checkNotNull(trust.open(envelope, ::testApprovalBytes))
        assertFalse(opened.terminalAgent)
        assertEquals("tab" to "s7", opened.target)
    }

    @Test fun staleOuterKindCannotRerouteASignedFeedEvent() {
        val envelope = notice(JSONObject().put("kind", "question"), eventId = "feed-held-pr-2")
        envelope.getJSONObject("cmuxMobile").put("kind", "permission")
        assertNull(trust.open(envelope, ::testApprovalBytes))
    }

    @Test fun signedPermissionActionsCarryOnlyReducerActions() {
        val options = org.json.JSONArray()
            .put(JSONObject().put("kind", "allow_once").put("id", "allow-id"))
            .put(JSONObject().put("kind", "reject_always").put("id", "deny-id"))
        val envelope = notice(JSONObject().put("kind", "permission").put("sessionId", "session-2")
            .put("options", options))
        envelope.getJSONObject("cmuxMobile").put("kind", "permission")
        val opened = checkNotNull(trust.open(envelope, ::testApprovalBytes))
        assertEquals(listOf(FeedAction.ALLOW, FeedAction.ALWAYS_DENY), opened.actionSpecs.map { it.action })
        assertTrue(opened.actionSpecs.all { it.action != FeedAction.OPEN })
    }

    @Test fun signedSingleChoiceQuestionCarriesOnlyBoundedOptionIndexes() {
        val questions = org.json.JSONArray().put(JSONObject()
            .put("question", "Which branch?")
            .put("multiSelect", false)
            .put("allowsOther", false)
            .put("options", org.json.JSONArray()
                .put(JSONObject().put("label", "main"))
                    .put(JSONObject().put("label", "dev\u0000"))))
        val envelope = notice(JSONObject()
            .put("kind", "question")
            .put("sessionId", "session-question")
            .put("questions", questions))
        envelope.getJSONObject("cmuxMobile").put("kind", "question")
        val opened = checkNotNull(trust.open(envelope, ::testApprovalBytes))
        assertEquals(listOf("main", "dev"), opened.actionSpecs.map { it.label })
        assertEquals(listOf(0, 1), opened.actionSpecs.map { it.answerIndex })
        assertTrue(opened.actionSpecs.all { it.action == FeedAction.ANSWER })
    }

    @Test fun signedQuestionWithOtherKeepsDirectChoicesAndViewOnlyAnswerFallback() {
        val envelope = notice(JSONObject()
            .put("kind", "question")
            .put("sessionId", "session-question-other")
            .put("questions", org.json.JSONArray().put(JSONObject()
                .put("question", "Which branch?")
                .put("allowsOther", true)
                .put("options", org.json.JSONArray()
                    .put(JSONObject().put("label", "main"))
                    .put(JSONObject().put("label", "dev"))))))
        envelope.getJSONObject("cmuxMobile").put("kind", "question")
        val opened = checkNotNull(trust.open(envelope, ::testApprovalBytes))
        assertEquals(listOf(FeedAction.ANSWER, FeedAction.ANSWER, FeedAction.OPEN),
            opened.actionSpecs.map { it.action })
        assertEquals("Answer…", opened.actionSpecs.last().label)
    }
}
