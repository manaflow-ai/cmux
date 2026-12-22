package dev.cmux.android

import org.junit.Assert.*
import org.junit.Test

class SettingsAccountTest {
    private fun mac(id: String, label: String) = IdentityDevice(
        listOf(id), label, "mac", true, "demo", false, null, null, false,
    )

    @Test fun matchingNamesGetDistinctStableSuffixes() {
        val list = listOf(
            mac("studio-3f2a", "Studio"),
            mac("mini-a1234", "Mini"),
            mac("mini-b1234", " mini "),
            mac("mini-b1234", " mini "),
        )
        val labels = deviceLabels(list)
        assertEquals(3, labels.size)
        assertEquals("Studio", labels["studio-3f2a"])
        assertEquals("Mini A1234", labels["mini-a1234"])
        assertEquals("mini B1234", labels["mini-b1234"])
        assertEquals(labels, deviceLabels(list.reversed()))
    }

    @Test fun ambiguousNormalizedIdentifiersStillLabelDifferentDevices() {
        val labels = deviceLabels(listOf(mac("ab-cd", "Home"), mac("abcd", "Home")))
        assertEquals(2, labels.values.toSet().size)
    }

    @Test fun deletionWarningRetainsPermanentConsequencesAndRenewalNotice() {
        val renewal = "Your subscription will keep renewing."
        assertTrue(accountDeletionMessage(renewal).contains(renewal))
        assertTrue(accountDeletionMessage(renewal).contains(accountDeletionMessage("")))
        assertTrue(accountDeletionMessage("").contains("permanently"))
        assertEquals(accountDeletionMessage(""), accountDeletionMessage("   "))
    }

    @Test fun folderExceptionsAlwaysOverrideGlobalPermission() {
        assertEquals("deny", settingsFolderMode(null, "allow", true))
        assertEquals("deny", settingsFolderMode("", "allow", true))
        assertEquals("deny", settingsFolderMode("studio", "deny", true))
        assertEquals("deny", settingsFolderMode("studio", "unknown", true))
        assertEquals("askFirst", settingsFolderMode("studio", "askFirst", true))
        assertEquals("allow", settingsFolderMode("studio", "allow", false))
        assertEquals("askFirst", settingsFolderMode("studio", null, false))
        assertEquals("allow", settingsFolderMode("studio", null, true))
    }

    @Test fun folderAccessDefaultsToAllowAndMigratesLegacyDefault() {
        assertEquals("allow", settingsFolderMode("studio", null, true))
        assertEquals("askFirst", settingsFolderMode("studio", null, false))
        // A pre-T99 Default follows the new default when Allow All was never saved.
        assertEquals("allow", settingsFolderMode("studio", "ask", true, false))
        // An old explicit Allow All value made Default a narrower, per-Mac choice.
        assertEquals("askFirst", settingsFolderMode("studio", "ask", true, true))
        assertEquals("askFirst", settingsFolderMode("studio", "ask", false, true))
        assertEquals("askFirst", settingsFolderMode("studio", "askFirst", true))
        assertFalse(settingsFolderHasOwnChoice("ask", true, false))
        assertTrue(settingsFolderHasOwnChoice("ask", true, true))
        assertFalse(settingsFolderHasOwnChoice(null, true, false))
    }

    @Test fun transparentBackgroundNeedsCustomIcon() {
        val automatic = TeamBadgeStyle("#FF453A", null, true).asPatch()
        assertTrue(automatic.has("emoji") && automatic.isNull("emoji"))
        assertFalse(automatic.getBoolean("transparent"))
        val blank = TeamBadgeStyle("#FF453A", "", true).asPatch()
        assertEquals("", blank.getString("emoji"))
        assertFalse(blank.getBoolean("transparent"))
        val custom = TeamBadgeStyle("#FF453A", "🌵", true).asPatch()
        assertEquals("🌵", custom.getString("emoji"))
        assertEquals("#FF453A", custom.getString("color"))
        assertTrue(custom.getBoolean("transparent"))
    }

    @Test fun plansMatchDemoOffersAndPeriods() {
        assertEquals(listOf("Go", "Pro", "Max"), demoOffers.map { it.plan })
        assertEquals(listOf("14.99", "74.99", "299.99"), demoOffers.map { it.monthly })
        assertEquals(listOf("143.90", "719.90", "2,879.90"), demoOffers.map { it.yearly })
    }

    @Test fun billingSceneNamesAreStableAndSafe() {
        val scenes = DemoBillingScene.entries
        assertEquals(scenes.size, scenes.map { it.route }.distinct().size)
        scenes.forEach { assertEquals(it, DemoBillingScene.parse(it.route)) }
        assertEquals(DemoBillingScene.Free, DemoBillingScene.parse(null))
        assertEquals(DemoBillingScene.Free, DemoBillingScene.parse("unknown"))
    }

    @Test fun onlyEligibleFreeAccountsSeeSetupAndItRetiresGo() {
        assertEquals(listOf("Pro", "Max"), demoSetupOffers.map { it.plan })
        assertFalse(DemoBillingState(DemoBillingScene.Free).skipSetup)
        assertFalse(DemoBillingState(DemoBillingScene.Loading).skipSetup)
        assertFalse(DemoBillingState(DemoBillingScene.OffersFailed).skipSetup)
        for (scene in listOf(
            DemoBillingScene.LoadFailed, DemoBillingScene.SignedOut, DemoBillingScene.Pro,
            DemoBillingScene.Web, DemoBillingScene.Team, DemoBillingScene.Unavailable,
            DemoBillingScene.Ineligible, DemoBillingScene.Restored,
        )) assertTrue(scene.route, DemoBillingState(scene).skipSetup)
    }

    @Test fun currentOfferMatchesEitherTheKnownProductOrTheWholeTier() {
        val pro = demoOffers.first { it.plan == "Pro" }
        val current = DemoBillingState(DemoBillingScene.Pro)
        assertTrue(current.isCurrent(pro, true))
        assertTrue(current.isCurrent(pro, false))
        assertFalse(current.canBuy(pro, false))
        val yearly = current.copy(activeYearly = true)
        assertFalse(yearly.canBuy(pro, true))
        assertTrue(yearly.canBuy(pro, false))
        assertTrue(yearly.canBuy(demoOffers.last(), true))
        val switched = yearly.purchase(pro, false)
        assertFalse(switched.canBuy(pro, false))
        assertTrue(switched.canBuy(pro, true))
    }

    @Test fun purchaseAndRestoreRetainOnlyTheConfirmedDemoPlan() {
        val free = DemoBillingState(DemoBillingScene.Free)
        assertEquals(DemoBillingScene.NoPurchases, free.restore().scene)
        val max = demoOffers.last()
        val paid = free.purchase(max, true)
        assertEquals("Max", paid.plan)
        assertTrue(paid.boughtInApp)
        assertTrue(paid.skipSetup)
        assertEquals(DemoBillingScene.Completed, paid.scene)
        val restored = paid.restore()
        assertEquals(DemoBillingScene.Restored, restored.scene)
        assertTrue(restored.isCurrent(max, true))
        assertFalse(restored.isCurrent(max, false))
    }

    @Test fun pendingOrIneligibleAccountsNeverGainPlanAccess() {
        for (scene in listOf(
            DemoBillingScene.Pending, DemoBillingScene.AwaitingServer, DemoBillingScene.Purchasing,
            DemoBillingScene.Restoring, DemoBillingScene.Web, DemoBillingScene.Team, DemoBillingScene.Ineligible,
            DemoBillingScene.Loading, DemoBillingScene.LoadFailed, DemoBillingScene.OffersLoading,
            DemoBillingScene.OffersFailed, DemoBillingScene.Unavailable, DemoBillingScene.SignedOut,
        )) {
            val state = DemoBillingState(scene)
            assertFalse(state.boughtInApp)
            assertSame(state, state.restore())
            demoOffers.forEach { offer ->
                assertFalse(state.canBuy(offer, false))
                assertSame(state, state.purchase(offer, true))
            }
        }
        assertEquals("Pro", DemoBillingState(DemoBillingScene.Web).plan)
        assertEquals("Free", DemoBillingState(DemoBillingScene.Team).plan)
    }

    @Test fun restoreWithoutASubscriptionLeavesSetupQuietAndReportsTheResultInSettings() {
        val restored = DemoBillingState(DemoBillingScene.Free).restore()
        assertEquals(DemoBillingScene.NoPurchases, restored.scene)
        assertTrue(restored.offers)
        assertFalse(restored.busy)
        assertEquals(null, restored.setupMessage)
        assertEquals("No active subscription was found.", restored.message)
        assertTrue(DemoBillingState(DemoBillingScene.LoadFailed).skipSetup)
        assertEquals(null, DemoBillingState(DemoBillingScene.RestoreError).setupMessage)
    }

    @Test fun pendingAndServerWaitStatesPreventASecondPurchase() {
        for (scene in listOf(DemoBillingScene.Pending, DemoBillingScene.AwaitingServer)) {
            val state = DemoBillingState(scene)
            assertTrue(state.waiting)
            assertTrue(state.setupMessage.orEmpty().isNotBlank())
            assertFalse(state.canBuy(demoOffers.first(), false))
            assertEquals(state, state.purchase(demoOffers.first(), false))
        }
    }

    @Test fun fullRenewalAmountIsPrimaryAndEquivalentUsesTwelveMonths() {
        assertEquals(listOf("11.99", "59.99", "239.99"), demoOffers.map { it.equivalent })
        for (offer in demoOffers) {
            assertEquals("$" + offer.yearly + " / year", offer.price(true))
            assertEquals("$" + offer.monthly + " / month", offer.price(false))
            assertTrue(offer.charge(true).contains(offer.yearly))
            assertTrue(offer.charge(false).contains(offer.monthly))
            assertTrue(offer.charge(true).contains("Renews automatically"))
            assertTrue(offer.features.isNotEmpty())
        }
    }

    @Test fun devicesUseMacOfflineReasonsWhenDisconnected() {
        val base = IdentityMac("studio", "Studio", false, "demo")
        for (reason in listOf("quit", "signed_out", "connections_off", "sleep")) {
            val device = base.copy(offlineReason = reason).asSettingsDevice()
            val detail = workspaceMacReason(base.name, reason).detail
            assertEquals(detail, device.settingsSubtitle(LiveStatus.OFFLINE))
            assertEquals(detail, device.settingsSubtitle(LiveStatus.FAILED))
            assertEquals("Connected", device.settingsSubtitle(LiveStatus.CONNECTED))
        }
        assertEquals("Offline", base.asSettingsDevice().settingsSubtitle(null))
        assertEquals("Online", base.copy(online = true).asSettingsDevice().settingsSubtitle(null))
    }
}
