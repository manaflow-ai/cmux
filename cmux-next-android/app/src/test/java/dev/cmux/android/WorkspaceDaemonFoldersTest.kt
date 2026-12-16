package dev.cmux.android

import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Test

class WorkspaceDaemonFoldersTest {
    @Test
    fun initialGrantListsOnlyUsableChildFolders() = runBlocking {
        val operations = mutableListOf<String>()
        val children = browseWorkspaceDirectories("", "Android", { "allowed_up_front" }) { request ->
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
        assertEquals(listOf("/My Documents"), children)
    }

    @Test
    fun lostGrantRetriesExactlyOnce() = runBlocking {
        val operations = mutableListOf<String>()
        val failure = runCatching {
            browseWorkspaceDirectories("/tmp", "Android", { "allowed_on_iphone" }) { request ->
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
            browseWorkspaceDirectories("~", "Android", { if (allowed) "allowed_up_front" else null }) { request ->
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
            browseWorkspaceDirectories("~", "Android", { "allowed_up_front" }) { request ->
                assertEquals("status", request.getString("op"))
                JSONObject()
            }
        }.exceptionOrNull()
        assertEquals("protocol", (failure as WorkspaceFolderError).code)
    }
}
