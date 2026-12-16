package dev.cmux.android

import java.time.Instant
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class ChiefHomeModelTest {
    @Test fun localOwnerProjectionPreservesOrderAndSanitizesFailureDetails() {
        val result = homeRows(JSONObject().put("rows", JSONArray("""
            [
              {"id":"outside","owner":"cloud","kind":"chief"},
              {"id":"first","muted":true,"unread":1,"preview":"See [results](https://example.org)."},
              {"id":"main","kind":"chief","name":"Chief","marked_unread":true,
               "chief_state":"working","activity_at":"2026-12-01T12:34:56.123Z",
               "preview":"**Ready** (turn failed on model: INTERNAL DETAILS)"},
              {"id":"main","name":"Duplicate"},
              {"name":"No id"}
            ]
        """)), "main", "Studio")
        assertEquals(listOf("first", "main"), result.map { it.id })
        assertEquals("See results.", result.first().preview)
        assertEquals("Untitled", result.first().title)
        assertTrue(result.first().muted)
        assertTrue(result.first().unread)
        assertTrue(result.last().markedUnread && result.last().unread && result.last().working)
        assertEquals("Main · Studio", result.last().detail)
        assertEquals(Instant.parse("2026-12-01T12:34:56.123Z"), result.last().activity)
        assertEquals("Ready Chief couldn’t finish this reply.", result.last().preview)
    }

    @Test fun cachedWindowIsBoundedAndClearsOnEmptyOwnerReply() {
        val rows = (1..40).map { HomeConversation("$it", "Conversation $it") }
        val window = HomeWindow()
        window.keep(rows)
        assertEquals(rows.take(20), window.rows)
        assertTrue(HomeWindow().rows.isEmpty())
        window.keep(emptyList())
        assertTrue(window.rows.isEmpty())
    }

    @Test fun pinnedGridLimitNeverDropsRows() {
        val pins = (1..11).map { HomeConversation("$it", "Project $it", pinned = true) }
        val loose = HomeConversation("loose", "Unread", unread = true)
        val sections = homeSections(listOf(loose) + pins, "", false)
        assertEquals(pins.take(9), sections.pinned)
        assertEquals(pins.drop(9) + loose, sections.rows)
    }

    @Test fun searchAndUnreadFilterFlattenPinsFirst() {
        val hit = HomeConversation("regular", "Update", preview = "Résumé pending.", unread = true)
        val pin = HomeConversation("pin", "Resume", pinned = true, unread = true)
        val other = HomeConversation("other", "Résumé")
        val rows = listOf(hit, pin, other)
        assertEquals(HomeSections(emptyList(), listOf(pin, hit)), homeSections(rows, "  RESUME ", true))
        assertEquals(listOf(pin, hit, other), homeSections(rows, "resume", false).rows)
        assertTrue(homeSections(rows, "", true).pinned.isEmpty())
    }

    @Test fun agentsOnlyAppearInTypedSearchOrThePicker() {
        val contacts = homeRecipients(
            listOf(HomeConversation("build", "Build", chief = true),
                HomeConversation("group", "Discussion"),
                HomeConversation("main", "Chief", chief = true, main = true)),
            listOf(WsItem("ws", "Project", "mac", "Mac",
                listOf(WsTab("a", "Review code", "agent"), WsTab("b", "Shell", "terminal")))),
        )
        assertEquals(listOf("main", "build"), homeSuggestions(contacts, "", emptySet(), false).map { it.id })
        assertEquals(listOf("build", "agent:a"), homeSuggestions(contacts, "", setOf("main"), true).map { it.id })
        assertEquals("agent:a", homeSuggestions(contacts, "code", emptySet(), false).single().id)
        assertNull(homeResolve(contacts, "person@example.org"))
    }

    @Test fun typedNameResolutionRejectsAmbiguousTokensAndRanksWordStarts() {
        val contacts = listOf(
            HomeRecipient("a", "Bring", "A"),
            HomeRecipient("b", "Release Ring", "B"),
            HomeRecipient("c", "Ring", "C"),
            HomeRecipient("d", "Ringtone", "D"),
        )
        assertEquals(listOf("b", "c", "d", "a"), homeSuggestions(contacts, "ring", emptySet(), false).map { it.id })
        assertNull(homeResolve(contacts, "rin"))
        assertEquals("c", homeResolve(contacts, ", RÍNG ;")?.id)
        assertEquals("d", homeResolve(contacts, "ringt")?.id)
        assertEquals(8, homeSuggestions((1..20).map { HomeRecipient("$it", "Name $it", "") }, "Name", emptySet(), false).size)
    }

    @Test fun onlyOneKnownMacRecipientIsRoutable() {
        val contacts = listOf(HomeRecipient("main", "Chief", ""), HomeRecipient("agent:1", "Build", "", true))
        val tokens = contacts.map { HomeToken(it.name, it.id) }
        assertNotNull(homeRecipientIssue(emptyList(), contacts))
        assertNotNull(homeRecipientIssue(listOf(HomeToken("Unknown", null)), contacts))
        assertNotNull(homeRecipientIssue(listOf(HomeToken("Old", "missing")), contacts))
        assertNotNull(homeRecipientIssue(tokens, contacts))
        tokens.forEach { assertNull(homeRecipientIssue(listOf(it), contacts)) }
    }

    @Test fun draftIsConsumedByTheChosenTabAndTeamOnlyOnce() {
        val a = WorkspaceSource("alpha", false)
        val b = WorkspaceSource("beta", false)
        a.keepChiefDraft("chat", "Please review", "one")
        a.preferredMac = "two"
        assertNull(a.takeChiefDraft("chat"))
        a.preferredMac = "one"
        b.preferredMac = "one"
        assertNull(a.takeChiefDraft("other"))
        assertNull(b.takeChiefDraft("chat"))
        assertEquals("Please review", a.takeChiefDraft("chat"))
        assertNull(a.takeChiefDraft("chat"))
    }

    @Test fun editingRecipientOrLosingItSuspendsConversationPreview() {
        val primary = HomeConversation("chief", "Chief", chief = true, main = true)
        val secondary = HomeConversation("docs", "Documentation", chief = true)
        val directory = homeRecipients(listOf(secondary, primary), emptyList())
        val tokens = directory.map { HomeToken(it.name, it.id) }
        val picked = listOf(tokens.first())
        assertTrue(directory.first().main)
        assertFalse(directory.last().main)
        assertEquals(directory.first(), homeComposeRecipient(picked, directory, false, null))
        assertNull(homeComposeRecipient(picked, directory, true, null))
        assertNull(homeComposeRecipient(picked, emptyList(), false, null))
        assertNull(homeComposeRecipient(tokens, directory, false, null))
        assertNull(homeComposeRecipient(listOf(HomeToken("Unknown", null)), directory, false, null))
        assertEquals(directory.first(), homeComposeRecipient(picked, emptyList(), false, directory.first()))
    }

    @Test fun identicalNamesRequireAnExplicitChoice() {
        val contacts = listOf(HomeRecipient("a", "Chief", "One"), HomeRecipient("b", "Chief", "Two"))
        assertNull(homeResolve(contacts, "Chief"))
        val selected = listOf(HomeToken("Chief", "b"))
        assertEquals(contacts.last(), homeComposeRecipient(selected, contacts, false, null))
    }
}
