package dev.cmux.android

import dev.cmux.android.FirstRunStep.*
import org.junit.Assert.*
import org.junit.Test

/** Mirrors SetupStepOrderTests and the first-run plan in SetupFlow. */
class OnboardingRouteTest {
    @Test fun newlyDiscoveredMacDoesNotDropLaterQuestions() {
        assertEquals(NOTIFICATIONS, PAIR.next(listOf(INTRO, TEAM, NOTIFICATIONS)))
        assertEquals(PERMISSIONS, PAIR.next(listOf(INTRO, TEAM, PERMISSIONS)))
        assertEquals(FINISH, PAIR.next(listOf(INTRO, TEAM)))
        assertEquals(FINISH, PAIR.next(emptyList()))
    }

    @Test fun creationUsesTeamProgressAndCannotTrapBack() {
        val plan = FirstRunStep.plan(2, false, true)
        assertEquals(listOf(INTRO, TEAM, PAIR, NOTIFICATIONS), plan)
        assertEquals(TEAM, CREATE.progressStep)
        assertEquals(PAIR, CREATE.next(plan))
        assertEquals(TEAM, PAIR.previous(plan))
        assertEquals(TEAM, CREATE.previous(plan))
        assertNull(INTRO.previous(plan))
    }

    @Test fun returningAccountSkipsSetupAndOptionalQuestions() {
        assertTrue(FirstRunStep.plan(1, true, false, "permissions").isEmpty())
        assertEquals(listOf(INTRO, NOTIFICATIONS), FirstRunStep.plan(1, true, true))
        assertEquals(listOf(INTRO, PAIR), FirstRunStep.plan(1, false, false))
        assertEquals(listOf(INTRO, TEAM), FirstRunStep.plan(0, true, false))
        assertEquals(listOf(INTRO, TEAM, PAIR), FirstRunStep.plan(null, false, false))
    }

    @Test fun permissionVariantOwnsNotificationPromptOnlyWhenOffered() {
        assertEquals(listOf(INTRO, PAIR, PERMISSIONS, NOTIFICATIONS),
            FirstRunStep.plan(1, false, true, "permissions-minimal"))
        for (style in listOf("permissions", "permissions-cards", "permissions-recommended")) {
            assertEquals(listOf(INTRO, PAIR, PERMISSIONS), FirstRunStep.plan(1, false, true, style))
        }
    }

    @Test fun planPageIsLastAndNeverTheOnlyReasonForSetup() {
        assertTrue(FirstRunStep.plan(1, true, false, sellsPlans = true).isEmpty())
        assertEquals(listOf(INTRO, PAIR, NOTIFICATIONS, PLANS), FirstRunStep.plan(1, false, true, sellsPlans = true))
        assertEquals(PLANS, FirstRunStep.requested("onboarding-plans"))
    }

    @Test fun routesKeepSignInSeparateFromTheAccountPages() {
        listOf("email", "email-error", "email-code", "signin", "welcome", "auth-error").forEach {
            assertNull(FirstRunStep.requested(it))
        }
        assertEquals(PAIR, FirstRunStep.requested("pair-settings"))
        assertEquals(INTRO, FirstRunStep.requested("setup-agent"))
        assertEquals(TEAM, FirstRunStep.requested("teams-error"))
        assertEquals(CREATE, FirstRunStep.requested("create-team"))
        assertEquals(PERMISSIONS, FirstRunStep.requested("permissions-cards"))
    }
}
