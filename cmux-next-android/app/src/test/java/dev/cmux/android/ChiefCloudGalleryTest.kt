package dev.cmux.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ChiefCloudGalleryTest {
    @Test
    fun cloudOnlyAppearsOnExplicitGalleryRoutesInDebugDemo() {
        for (scene in listOf("chief-cloud", "chief-machines-detail", "chief-cloud-chats", "chief-automations", "chief-github")) {
            assertTrue(isCloudGallery(true, true, scene))
            assertFalse(isCloudGallery(true, false, scene))
            assertFalse(isCloudGallery(false, true, scene))
            assertFalse(isCloudGallery(false, false, scene))
        }
        for (scene in listOf("chief", "chief-home", "chief-cloudy", "cloud", "settings")) {
            assertFalse(isCloudGallery(true, true, scene))
        }
    }

    @Test
    fun machineGalleryMatchesPlanAndSupportsTransition() {
        assertEquals(listOf("Pause", null, "Start"), galleryMachines.map { it.powerAction })
        assertEquals(2, galleryMachines.count { it.status != GalleryMachineStatus.PAUSED })
        assertTrue(galleryMachines.all { it.memory in galleryMemory })
        assertFalse(32 in galleryMemory)
        assertEquals("Before Xcode 27", galleryMachines.first().snapshot)
    }

    @Test
    fun automationGalleryShowsFailuresAndPausedRunsSeparately() {
        assertEquals(listOf("Needs you", "Today", "Later", "Paused"), galleryAutomations.map { it.section })
        assertTrue(galleryAutomations.single { it.failed }.enabled)
        assertFalse(galleryAutomations.single { !it.enabled }.failed)
    }

    @Test
    fun cloudChatsShowSavedRowsAndQuietInitialWait() {
        assertEquals(3, galleryKeptChats.size)
        assertEquals("Up to 40 s", galleryWaitTime(4))
        assertEquals("5 s · up to 40 s", galleryWaitTime(5))
    }
}
