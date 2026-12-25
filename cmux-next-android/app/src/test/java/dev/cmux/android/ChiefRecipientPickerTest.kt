package dev.cmux.android

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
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

    @Test fun sectionIndexUsesOriginalLettersAndAlwaysIncludesNumbers() {
        val sections = chiefRecipientSections(contacts)
        assertEquals("ABCDEFGHIJKLMNOPQRSTUVWXYZ#", chiefRecipientIndex.joinToString(""))
        assertEquals(listOf("A", "C", "Z", "É"), sections.map { it.letter })
        assertEquals("#", chiefRecipientSections(listOf(HomeRecipient("n", "4", ""))).single().letter)
        assertEquals("Émile", sections.last().entries.single().name)
    }

    @Test fun searchAndSelectedFilteringMatchToField() {
        val excluding = setOf("c1")
        val sections = chiefRecipientSections(contacts, excluding)
        assertEquals(setOf("c2", "c3", "z", "a"), sections.flatMap { it.entries }.map { it.id }.toSet())
        assertEquals("Émile", homeSuggestions(contacts, "emile", excluding, false).single().name)
        assertTrue(homeSuggestions(contacts, "Chief", excluding, false).isEmpty())
        assertTrue(homeSuggestions(contacts, "mac", excluding, false).isEmpty())
    }

    @Test fun duplicateNamesKeepDirectoryOrder() {
        val duplicate = contacts + HomeRecipient("c4", "Chief", "Build · Mac")
        val entries = chiefRecipientSections(duplicate).flatMap { it.entries }
        assertEquals(listOf("a", "c1", "c4", "c2", "z", "c3"), entries.map { it.id })
    }

    @Test fun lastNameSortIgnoresShortHonorificsAndUsesSecondWord() {
        assertEquals("HOPPER", chiefRecipientSortKey("Dr. Grace Hopper"))
        assertEquals("MARIE", chiefRecipientSortKey("Alex Marie Smith"))
        assertEquals("MARTIN", chiefRecipientSortKey("Prof. Martin"))
        assertEquals("A. B.", chiefRecipientSortKey("A. B."))
        val sections = chiefRecipientSections(listOf(HomeRecipient("x", "Ada West", ""), HomeRecipient("y", "Zoe Kane", "")))
        assertEquals(listOf("K", "W"), sections.map { it.letter })
    }

    @Test fun emptyAndMissingSectionJumpsMatchIOS() {
        val sections = chiefRecipientSections(contacts.dropLast(1))
        assertNull(chiefRecipientIndexRow(emptyList(), "A"))
        assertEquals(0, chiefRecipientIndexRow(sections, "#"))
        assertEquals(0, chiefRecipientIndexRow(sections, "B"))
        assertEquals(2, chiefRecipientIndexRow(sections, "C"))
        assertEquals(2, chiefRecipientIndexRow(sections, "Y"))
        assertEquals(5, chiefRecipientIndexRow(sections, "Z"))
    }

    @Test fun primaryAvatarAndAgentInitialsDifferFromChiefNames() {
        assertEquals("A", chiefRecipientInitials(contacts[2], "A"))
        assertEquals("C", chiefRecipientInitials(contacts[2], null))
        assertEquals("C", chiefRecipientInitials(contacts[3], null))
        assertEquals("CL", chiefRecipientInitials(contacts[3].copy(agent = true), null))
        assertEquals("CX", chiefRecipientInitials(HomeRecipient("cx", "Codex", "", agent = true, harness = "codex"), null))
        assertEquals("😊", chiefRecipientInitials(HomeRecipient("emoji", "😊", "", agent = true), null))
    }

    @Test fun contactPickerUsesMacOnlyDirectoryAndEveryDemoAgentIsRoutable() {
        val workspaces = newMessageSampleWorkspaces()
        val directory = homeRecipients(chiefSampleRows("chief-compose-picker"), workspaces)
        val sections = chiefRecipientSections(directory)
        assertEquals(listOf("B", "C", "R"), sections.map { it.letter })
        assertEquals(listOf("conv-builder", "conv-builder-2"), sections.first().entries.map { it.id })
        assertEquals(listOf("Chief", "Claude", "Claude", "Claude", "Claude", "Codex", "Codex"),
            sections[1].entries.map { it.name })
        assertEquals(listOf("Reviewer"), sections[2].entries.map { it.name })
        assertEquals(listOf("CL", "CL", "CL", "CL", "CX", "CX"),
            sections[1].entries.filter { it.agent }.map { chiefRecipientInitials(it, null) })
        for (agent in directory.filter { it.agent }) {
            val target = requireNotNull(findWorkspace(workspaces, agent.id, demo = true))
            assertEquals(agent.id.removePrefix("agent:"), target.active)
        }
        assertEquals("Refactor transport layer", WorkspaceDemo.items.first().tabs.first().title)
    }

    @Test fun typedClaudeShowsFourWorkspaceNames() {
        val directory = homeRecipients(chiefSampleRows("chief-compose-agent"), newMessageSampleWorkspaces())
        val matches = homeSuggestions(directory, "Claude", emptySet(), false)
        assertEquals(listOf("Claude · cmux", "Claude · cmux-next-ios", "Claude · fleet", "Claude · zed"),
            matches.map { it.detail })
        assertEquals(listOf("main", "conv-builder", "conv-reviewer", "conv-builder-2"),
            homeSuggestions(directory, "", emptySet(), false).map { it.id })
    }

    @Test fun manySceneIncludesTwentySixExtraChiefsAndBothBuilders() {
        val chiefs = chiefSampleRows("chief-compose-many").filter { it.chief }
        assertEquals("Chief", chiefs.first().title)
        assertEquals("Atlas", chiefs[1].title)
        assertEquals((1..26).map { "Chief $it" }, chiefs.drop(2).take(26).map { it.title })
        assertEquals(listOf("Builder", "Reviewer", "Builder"), chiefs.takeLast(3).map { it.title })
    }

    @Test fun renamedAgentUsesItsSessionHarnessIndependentOfTitleOrBadge() {
        val workspace = requireNotNull(daemonWorkspace(JSONObject("""
            {"key":"ws","macId":"mac","title":"Studio","screens":[{"panes":[{"tabs":[
              {"surface":1,"kind":"conversation","name":"Review code","agent_name":"claude",
               "conversation":{"agent_session":{"session":"one","harness":"codex"}}},
              {"surface":2,"kind":"conversation","name":"Codex",
               "conversation":{"agent_session":{"session":"two","harness":"claude"}}},
              {"surface":3,"kind":"conversation","name":"Codex",
               "conversation":{"agent_session":{"session":"three"}}}
            ]}]}]}
        """)))
        val agents = homeRecipients(emptyList(), listOf(workspace))
        assertEquals(listOf("agent:one", "agent:two", "agent:three"), agents.map { it.id })
        assertEquals(listOf("Review code", "Codex", "Codex"), agents.map { it.name })
        assertEquals(listOf("Codex · Studio", "Claude · Studio", "Agent · Studio"), agents.map { it.detail })
        assertEquals(listOf("CX", "CO", "CO"), agents.map { chiefRecipientInitials(it, null) })
        assertEquals(agents.first(), homeSuggestions(agents, "review", emptySet(), false).single())
        assertEquals("one", findWorkspace(listOf(workspace), agents.first().id, demo = false)?.active)
    }

    @Test fun backspaceSelectsThenRemovesOnlyTheLastRecipient() {
        val first = HomeToken("Builder", "one")
        val second = HomeToken("Builder", "two")
        val draft = HomeRecipientDraft().add(first).add(second)
        val highlighted = requireNotNull(draft.backspace())
        assertEquals(draft.copy(selected = second), highlighted)
        assertEquals(HomeRecipientDraft(listOf(first)), highlighted.backspace())
        assertEquals(HomeRecipientDraft(listOf(second)), draft.copy(selected = first).backspace())
        assertNull(HomeRecipientDraft().backspace())
    }

    @Test fun removingAnInvalidRecipientDoesNotRecoverItsLabelOrDiscardTheQuery() {
        val invalid = HomeToken("Unknown", null)
        val draft = HomeRecipientDraft().add(invalid)
        assertEquals(HomeRecipientDraft(), draft.backspace()?.backspace())
        val editing = draft.edit("B")
        assertNull(editing.backspace())
        val highlighted = editing.copy(selected = invalid)
        assertEquals(HomeRecipientDraft(text = "B"), highlighted.backspace())
        assertEquals(editing.edit("Bu"), highlighted.edit("Bu"))
    }

    @Test fun addingDropsSelectionAndSuppressesDuplicateContactsOrHandles() {
        val known = HomeToken("Builder", "one")
        val invalid = HomeToken("Unknown", null)
        val draft = HomeRecipientDraft(listOf(known, invalid))
        val editing = draft.copy(text = "typed", selected = known)
        assertEquals(draft, editing.add(known.copy(label = "New name")))
        assertEquals(draft, editing.add(invalid.copy(label = "UNKNOWN")))
        val second = HomeToken("Unknown", "unknown")
        assertEquals(HomeRecipientDraft(draft.tokens + second), editing.add(second))
    }
}
