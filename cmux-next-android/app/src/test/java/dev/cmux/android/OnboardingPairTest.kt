package dev.cmux.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class OnboardingPairTest {
    private val laptop = IdentityMac("one", "Laptop", true, "office")
    private val mini = IdentityMac("two", "Mini", true, "office")
    private val desktop = IdentityMac("three", "Desktop", true, "personal-user")

    @Test
    fun askEachOnlineMacInTheSelectedSpace() {
        val sleeping = laptop.copy(id = "four", online = false)
        assertEquals(listOf(laptop, mini), pairingTargets(listOf(desktop, laptop, sleeping, mini), "office"))
        assertEquals(listOf(desktop), pairingTargets(listOf(laptop, desktop), "personal-user"))
    }

    @Test
    fun neverAskAnotherSpaceWhenChosenSpaceHasNoOnlineMac() {
        val offline = desktop.copy(online = false)
        assertTrue(pairingTargets(listOf(offline, laptop, mini), "personal-user").isEmpty())
        assertTrue(pairingTargets(listOf(offline), "office").isEmpty())
        assertTrue(pairingTargets(emptyList(), "office").isEmpty())
    }

    @Test
    fun demoStatesAndFailureTypesMatchLiveApprovalPhases() {
        assertTrue(demoApprovals("pair").isEmpty())
        assertEquals(ApprovalPhase.READY, demoApprovals("pair-review").single().phase)
        assertEquals(ApprovalPhase.ASKING, demoApprovals("pair-asking").single().phase)
        val cases = mapOf(
            IdentityIssue.OTHER to "pair-expired",
            IdentityIssue.DECLINED to "pair-declined",
            IdentityIssue.CHANGED_KEY to "pair-changed-key",
            IdentityIssue.SIGNED_OUT to "pair-signed-out",
            IdentityIssue.OFFLINE to "pair-offline",
        )
        cases.forEach { (issue, scene) ->
            assertEquals(approvalPhase(issue), demoApprovals(scene).single().phase)
        }
    }

    @Test
    fun readyMacWinsRegardlessOfDiscoveryOrder() {
        val rows = listOf(
            ApprovalRow("1", "First", ApprovalPhase.CONNECTING),
            ApprovalRow("2", "Second", ApprovalPhase.ASKING),
            ApprovalRow("3", "Third", ApprovalPhase.DECLINED),
            ApprovalRow("4", "Zulu", ApprovalPhase.READY),
            ApprovalRow("5", "Alpha", ApprovalPhase.READY),
        )
        assertEquals(listOf("5", "4", "2", "1", "3"), sortedApprovals(rows).map { it.id })
        assertEquals(sortedApprovals(rows), sortedApprovals(rows.reversed()))
    }

    @Test
    fun keyChangeOrSignedOutSessionCannotReopenApproval() {
        assertNull(ApprovalPhase.CHANGED_KEY.retryLabel)
        assertNull(ApprovalPhase.SIGNED_OUT.retryLabel)
        assertNull(ApprovalPhase.ASKING.retryLabel)
        assertNull(ApprovalPhase.READY.retryLabel)
        assertEquals("Ask Again", ApprovalPhase.DECLINED.retryLabel)
        assertEquals("Try Again", ApprovalPhase.OFFLINE.retryLabel)
        assertEquals("Try Again", ApprovalPhase.FAILED.retryLabel)
    }
}
