package dev.cmux.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class ChiefRecipientPickerTest {
    private val contacts = listOf(
        HomeRecipient("z", "Zoë", "Chief · Mac"),
        HomeRecipient("a", "Ada", "Agent · Studio"),
        HomeRecipient("c1", "Chief", "Main · Mac", main = true),
        HomeRecipient("c2", "Claude", "Chief · Mac"),
        HomeRecipient("c3", "Émile", "Chief · Mac"),
    )

    @Test fun sectionsFoldAccentsAndSortWithSideIndex() {
        val sections = chiefRecipientSections(contacts)
        assertTrue(chiefRecipientIndex(sections).containsAll(listOf("A", "C", "E", "Z")))
        assertEquals(26, chiefRecipientIndex(sections).size)
        assertEquals(listOf("Ada"), sections[0].entries.map { it.name })
        assertEquals(listOf("Émile"), sections[2].entries.map { it.name })
    }

    @Test fun searchAndSelectedFilteringMatchToField() {
        val sections = chiefRecipientSections(contacts, query = "mac", excluding = setOf("c1"))
        assertEquals(listOf("Claude", "Émile", "Zoë"), sections.flatMap { it.entries }.map { it.name })
        assertTrue(chiefRecipientSections(contacts, query = "nobody").isEmpty())
    }

    @Test fun duplicateNamesUseDetailAndIdForStableOrder() {
        val duplicate = contacts + HomeRecipient("c4", "Chief", "Build · Mac")
        val entries = chiefRecipientSections(duplicate).flatMap { it.entries }
        assertEquals(listOf("a", "c4", "c1", "c2", "c3", "z"), entries.map { it.id })
    }
}
