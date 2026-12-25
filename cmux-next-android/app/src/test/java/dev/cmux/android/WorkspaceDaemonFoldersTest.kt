package dev.cmux.android

import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class WorkspaceDaemonFoldersTest {
    @Test
    fun initialGrantListsFilesAndPrivacyLocksButDropsInvalidChildNames() = runBlocking {
        val operations = mutableListOf<String>()
        val children = browseWorkspaceFolderListing("", "Android", false, { "allowed_up_front" }) { request ->
            val op = request.getString("op")
            operations.add(op)
            when (op) {
                "status" -> JSONObject().put("granted", false)
                "grant" -> {
                    assertEquals("allowed_up_front", request.getString("trigger"))
                    assertEquals("Android", request.getString("name"))
                    JSONObject().put("granted", true)
                }
                "list" -> {
                    assertEquals("~", request.getString("path"))
                    assertEquals("0", request.getString("hidden"))
                    JSONObject("""{"path":"/","entries":[
                        {"kind":"folder","name":"My Documents"},
                        {"kind":"folder","name":"locked","locked":"privacy"},
                        {"kind":"folder","name":".."},
                        {"kind":"folder","name":"a/b"},
                        {"kind":"file","name":"notes"},
                        {"kind":"link","name":"shortcut"}
                    ]}""")
                }
                else -> error("unexpected operation")
            }
        }
        assertEquals(listOf("status", "grant", "list"), operations)
        assertEquals("/", children.path)
        assertEquals(listOf("My Documents", "locked", "notes", "shortcut"), children.entries.map { it.name })
        assertEquals(true, children.entries[1].locked)
    }

    @Test
    fun lostGrantRetriesExactlyOnce() = runBlocking {
        val operations = mutableListOf<String>()
        val failure = runCatching {
            browseWorkspaceFolderListing("/tmp", "Android", false, { "allowed_on_iphone" }, first = true) { request ->
                val op = request.getString("op")
                operations.add(op)
                if (op == "list") throw WorkspaceFolderError("not_granted")
                JSONObject().put("granted", true)
            }
        }.exceptionOrNull()
        assertEquals("not_granted", (failure as WorkspaceFolderError).code)
        assertEquals(listOf("status", "list", "grant", "list"), operations)
    }

    @Test
    fun revocationWhileStatusPendingPreventsGrantAndList() = runBlocking {
        var allowed = true
        val failure = runCatching {
            browseWorkspaceFolderListing("~", "Android", false, { if (allowed) "allowed_up_front" else null }) { request ->
                assertEquals("status", request.getString("op"))
                allowed = false
                JSONObject().put("granted", false)
            }
        }.exceptionOrNull()
        assertEquals("not_granted", (failure as WorkspaceFolderError).code)
    }

    @Test
    fun malformedStatusCannotCauseGrant() = runBlocking {
        val failure = runCatching {
            browseWorkspaceFolderListing("~", "Android", false, { "allowed_up_front" }) { request ->
                assertEquals("status", request.getString("op"))
                JSONObject()
            }
        }.exceptionOrNull()
        assertEquals("protocol", (failure as WorkspaceFolderError).code)
    }

    @Test
    fun richListingPreservesMetadataAndMapsUnknownKinds() = runBlocking {
        val calls = mutableListOf<JSONObject>()
        val listing = browseWorkspaceFolderListing(
            path = "~/code", device = "Pixel", hidden = true,
            trigger = { "allowed_on_iphone" }, first = false,
        ) { request ->
            calls += request
            assertEquals("list", request.getString("op"))
            assertEquals("~/code", request.getString("path"))
            assertEquals("1", request.getString("hidden"))
            JSONObject("""{"path":"/Users/a/code","home":"/Users/a","truncated":true,"entries":[
                {"name":"src","kind":"folder","hidden":true},
                {"name":"readme","kind":"file","size":42,"modified_ms":1700000000000},
                {"name":"socket","kind":"device","locked":"privacy"},
                {"name":"../escape","kind":"folder"},
                {"name":"bad\u0000name","kind":"folder"}
            ]}""")
        }
        assertEquals(1, calls.size)
        assertEquals("/Users/a/code", listing.path)
        assertEquals("/Users/a", listing.home)
        assertTrue(listing.truncated)
        assertEquals(3, listing.entries.size)
        assertEquals(WorkspaceFolderEntry("src", "folder", hidden = true), listing.entries[0])
        assertEquals(WorkspaceFolderEntry("readme", "file", size = 42, modifiedMs = 1700000000000), listing.entries[1])
        assertEquals(WorkspaceFolderEntry("socket", "other", locked = true), listing.entries[2])
    }

    @Test
    fun listingRetainsParentAndFullDiskMetadata() = runBlocking {
        val listing = browseWorkspaceFolderListing(
            "/Users/demo/Projects", "Android", false, { "allowed_up_front" }, first = false,
        ) {
            JSONObject("""{"path":"/Users/demo/Projects","parent":"/Users/demo","home":"/Users/demo","full_disk":true,"entries":[]}""")
        }
        assertEquals("/Users/demo", listing.parent)
        assertEquals("/Users/demo", listing.home)
        assertTrue(listing.fullDisk)
    }

    @Test
    fun firstListingChecksStatusAndGrantButLaterListingDoesNot() = runBlocking {
        val firstOps = mutableListOf<String>()
        browseWorkspaceFolderListing("~", "Android", false, { "allowed_up_front" }, first = true) { request ->
            firstOps += request.getString("op")
            when (request.getString("op")) {
                "status" -> JSONObject().put("granted", false)
                "grant" -> JSONObject().put("granted", true)
                else -> JSONObject("""{"path":"/","entries":[]}""")
            }
        }
        assertEquals(listOf("status", "grant", "list"), firstOps)

        val laterOps = mutableListOf<String>()
        browseWorkspaceFolderListing("/tmp", "Android", false, { "allowed_on_iphone" }, first = false) { request ->
            laterOps += request.getString("op")
            JSONObject("""{"path":"/tmp","entries":[]}""")
        }
        assertEquals(listOf("list"), laterOps)
    }

    @Test
    fun permissionRevokedAfterResponsePreventsReturningListing() = runBlocking {
        var allowed = true
        val failure = runCatching {
            browseWorkspaceFolderListing("~", "Android", false, { if (allowed) "allowed_on_iphone" else null }, first = false) {
                allowed = false
                JSONObject("""{"path":"/","entries":[]}""")
            }
        }.exceptionOrNull()
        assertEquals("not_granted", (failure as WorkspaceFolderError).code)
    }

    @Test
    fun invalidRootIsProtocolError() = runBlocking {
        val failure = runCatching {
            browseWorkspaceFolderListing("~", "Android", false, { "allowed_on_iphone" }, first = false) {
                JSONObject("""{"path":"relative","entries":[]}""")
            }
        }.exceptionOrNull()
        assertEquals("protocol", (failure as WorkspaceFolderError).code)
    }
}
