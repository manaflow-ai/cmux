package dev.cmux.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class BrowserProfilesTest {
    @Test
    fun profileIdentityIsStableAndOpaque() {
        assertNull(browserProfileName(" \t"))
        assertNotEquals(browserProfileName("Mac"), browserProfileName("mac"))
        assertEquals("cmux-mac-ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
            browserProfileName("abc"))
        assertTrue(browserProfileName("../Mac/💻")!!.matches(Regex("cmux-mac-[0-9a-f]{64}")))
    }

    @Test
    fun deleteTargetsOnlySelectedExistingProfilesOnce() {
        val selected = browserProfileName("a")!!
        val existing = setOf("Default", selected, browserProfileName("b")!!)
        val removed = mutableListOf<String>()
        assertTrue(deleteBrowserProfiles(listOf("a", "a", "missing"), existing, removed::add))
        assertEquals(listOf(selected), removed)
        assertFalse(deleteBrowserProfiles(listOf("a", ""), existing, removed::add))
        assertEquals(listOf(selected), removed)
    }

    @Test
    fun inUseAndFailedDeletesReportFailureWithoutSkippingOtherMacs() {
        val names = listOf("a", "b", "c").map { browserProfileName(it)!! }
        val attempted = mutableSetOf<String>()
        assertFalse(deleteBrowserProfiles(listOf("a", "b", "c"), names.toSet()) {
            attempted.add(it)
            if (it == names[0]) throw IllegalStateException()
            it != names[1]
        })
        assertEquals(names.toSet(), attempted)
        assertFalse(deleteBrowserProfiles(listOf("a"), names.toSet()) { false })
    }

    @Test
    fun revokedOrForeignMappingNeverReusesAnExistingProfile() {
        val owner = browserProfileName("a")!!
        val active = selectBrowserProfile(owner, null)
        assertEquals(owner, profileOwner(active))
        assertEquals(active, selectBrowserProfile(owner, active))
        assertNotEquals(active, selectBrowserProfile(owner, null))
        assertNotEquals(owner, selectBrowserProfile(owner, owner))
        val other = browserProfileName("b")!!
        assertEquals(other, profileOwner(selectBrowserProfile(other, active)))
    }

    @Test
    fun cleanupIncludesRetiredProfilesAndPreservesOtherMacs() {
        val first = browserProfileName("a")!!
        val second = browserProfileName("b")!!
        val old = "$first-" + "a".repeat(32)
        val busy = "$first-" + "b".repeat(32)
        val other = "$second-" + "c".repeat(32)
        val attempted = mutableListOf<String>()
        assertFalse(deleteBrowserProfiles(listOf("a"), setOf(first, old, busy, second, other, "Default")) {
            attempted.add(it)
            it != busy
        })
        assertEquals(listOf(first, old, busy), attempted)
    }

    @Test
    fun unrelatedNamesCannotBeSelectedForSignOut() {
        val owner = browserProfileName("mac")!!
        assertEquals(owner, profileOwner(owner))
        assertEquals(owner, profileOwner("$owner-" + "1".repeat(32)))
        assertNull(profileOwner("Default"))
        assertNull(profileOwner("prefix-$owner"))
        assertNull(profileOwner("$owner-arbitrary"))
        assertNull(profileOwner("$owner-" + "z".repeat(32)))
        assertNull(profileOwner("$owner-" + "a".repeat(33)))
    }
}
