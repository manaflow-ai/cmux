package dev.cmux.android

import android.content.Context
import android.content.ContextWrapper
import android.database.sqlite.SQLiteDatabase
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.io.File
import java.util.UUID
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class WorkspaceTabMemoryDeviceTest {
    private fun isolated(test: suspend (Context) -> Unit) = runBlocking {
        val app = InstrumentationRegistry.getInstrumentation().targetContext
        val directory = File(app.noBackupFilesDir, "workspace-test-${UUID.randomUUID()}")
        check(directory.mkdir())
        val context = object : ContextWrapper(app) {
            override fun getApplicationContext(): Context = this
            override fun getNoBackupFilesDir(): File = directory
        }
        try {
            test(context)
        } finally {
            directory.deleteRecursively()
        }
    }

    @Test fun selectionSurvivesReopenWithoutCrossingMacTeamOrAccount() = isolated { app ->
        val store = WorkspaceTabMemory(app, "account-a", "team-a")
        val team = WorkspaceTabMemory(app, "account-a", "team-b")
        val account = WorkspaceTabMemory(app, "account-b", "team-a")
        store.set("studio", "w1", "old")
        store.set("studio", "w1", "new")
        store.set("book", "w1", "book-tab")
        team.set("studio", "w1", "team-tab")
        account.set("studio", "w1", "other-tab")
        val restored = WorkspaceTabMemory(app, "account-a", "team-a")
        assertEquals(mapOf(("studio" to "w1") to "new", ("book" to "w1") to "book-tab"), restored.load())
        restored.set("studio", "w1", null)
        assertEquals(mapOf(("book" to "w1") to "book-tab"), store.load())
        assertEquals("team-tab", team.load()["studio" to "w1"])
        assertEquals("other-tab", account.load()["studio" to "w1"])
        val file = File(app.noBackupFilesDir, "workspace-tabs.db")
        SQLiteDatabase.openDatabase(file.path, null, SQLiteDatabase.OPEN_READONLY).use { db ->
            db.rawQuery("SELECT account, team FROM last_tab", null).use { cursor ->
                assertTrue(cursor.moveToFirst())
                assertNotEquals("account-a", cursor.getString(0))
                assertNotEquals("team-a", cursor.getString(1))
            }
        }
    }

    @Test fun accountDeletionFencesOldWritersOnEveryTeam() = isolated { app ->
        val first = WorkspaceTabMemory(app, "deleted", "first")
        val second = WorkspaceTabMemory(app, "deleted", "second")
        val other = WorkspaceTabMemory(app, "kept", "first")
        first.set("mac", "w", "1")
        second.set("mac", "w", "2")
        other.set("mac", "w", "3")
        WorkspaceTabMemory.forget(app, "deleted")
        first.set("mac", "w", "late-write")
        assertTrue(WorkspaceTabMemory(app, "deleted", "first").load().isEmpty())
        assertTrue(WorkspaceTabMemory(app, "deleted", "second").load().isEmpty())
        assertEquals("3", other.load()["mac" to "w"])
        val fresh = WorkspaceTabMemory(app, "deleted", "first")
        fresh.set("mac", "w", "new-owner")
        first.set("mac", "w", null)
        assertTrue(first.load().isEmpty())
        assertEquals("new-owner", fresh.load()["mac" to "w"])
    }

    @Test fun retiredSessionCannotOverwriteTheSameAccountsNextLogin() = isolated { app ->
        val lease = AccountPreferenceLease(app.getSharedPreferences("test.retired", Context.MODE_PRIVATE), "old")
        val old = WorkspaceTabMemory(app, "returning", "team") { lease.current }
        old.set("mac", "w", "before")
        lease.close()
        val fresh = WorkspaceTabMemory(app, "returning", "team")
        assertEquals("before", fresh.load()["mac" to "w"])
        fresh.set("mac", "w", "fresh")
        val fold = "group/mac/itm_g_x/nested"
        assertTrue(fresh.saveHistory(listOf(WorkspaceHistoryChange(mapOf(fold to true)))))
        old.set("mac", "w", "retired")
        assertTrue(!old.saveHistory(listOf(WorkspaceHistoryChange(mapOf(fold to false), directory = "mac" to "/late"))))
        assertTrue(old.load().isEmpty())
        assertEquals(WorkspaceHistoryState(), old.history())
        assertEquals("fresh", fresh.load()["mac" to "w"])
        assertEquals(setOf(fold), fresh.history().folds)
        assertTrue(fresh.history().folders.isEmpty())
    }

    @Test fun historySurvivesReopenAndOldWritersCannotResurrectDeletedData() = isolated { app ->
        val first = WorkspaceTabMemory(app, "history-a", "team")
        val other = WorkspaceTabMemory(app, "history-b", "team")
        val fold = "group/mac/itm_g_x/nested"
        val changes = (1..7).map { WorkspaceHistoryChange(directory = "mac" to "/project/$it") } +
            WorkspaceHistoryChange(directory = "mac" to "/project/4") +
            WorkspaceHistoryChange(directory = "book" to "~/other") +
            WorkspaceHistoryChange(mapOf(fold to true, "group/book/itm_g_x/nested" to false)) +
            WorkspaceHistoryChange(mapOf(fold to false), learned = true)
        assertTrue(first.saveHistory(changes))
        assertEquals(WorkspaceHistoryState(), other.history())
        val restored = WorkspaceTabMemory(app, "history-a", "another-team").history()
        assertEquals(setOf(fold, "open/group/book/itm_g_x/nested"), restored.folds)
        assertEquals(listOf(4, 7, 6, 5, 3).map { "/project/$it" }, restored.folders["mac"])
        assertEquals(listOf("~/other"), restored.folders["book"])
        assertTrue(other.saveHistory(listOf(WorkspaceHistoryChange(mapOf(fold to false)))))
        WorkspaceTabMemory.forget(app, "history-a")
        assertTrue(!first.saveHistory(changes))
        assertEquals(WorkspaceHistoryState(), WorkspaceTabMemory(app, "history-a", "team").history())
        assertEquals(setOf("open/$fold"), other.history().folds)
    }

    @Test fun tabOnlyDatabaseUpgradesWithoutLosingItsSelections() = isolated { app ->
        val store = WorkspaceTabMemory(app, "upgraded", "team")
        store.set("mac", "workspace", "tab")
        val file = File(app.noBackupFilesDir, "workspace-tabs.db")
        SQLiteDatabase.openDatabase(file.path, null, SQLiteDatabase.OPEN_READWRITE).use { db ->
            db.execSQL("DROP TABLE workspace_fold")
            db.execSQL("DROP TABLE recent_directory")
            db.version = 1
        }
        assertTrue(store.saveHistory(listOf(WorkspaceHistoryChange(mapOf("group/m/g" to true)))))
        assertEquals("tab", store.load()["mac" to "workspace"])
        assertEquals(setOf("group/m/g"), store.history().folds)
    }

    @Test fun legacyImportRequiresTheExistingLoginAndRetriesAfterFailure() = isolated { app ->
        val name = "workspace-history-test-" + UUID.randomUUID()
        val prefs = app.getSharedPreferences(name, Context.MODE_PRIVATE)
        val key = "workspaceFolds.team"
        val expected = setOf("group/mac/project", "open/group/other/project")
        val user = LaunchSession("migrating", false)
        try {
            prefs.edit().putStringSet(key, expected + "group/mac/itm_g_pending-new").commit()
            val old = AccountPreferences(prefs)
            old.migrateFolds(user.copy(review = true), "original") { _, _ -> error("review import") }
            old.migrateFolds(user, "original") { _, _ -> false }
            old.activate(user, "original", false) { null }
            assertTrue(prefs.contains(key))
            val restored = AccountPreferences(prefs)
            restored.migrateFolds(LaunchSession("someone-else", false), "other") { _, _ -> error("cross-account import") }
            val store = WorkspaceTabMemory(app, user.ownerId, "team")
            restored.migrateFolds(user, "original") { team, change ->
                assertEquals("team", team)
                store.saveHistory(listOf(change))
            }
            assertEquals(expected, store.history().folds)
            assertTrue(!prefs.contains(key))
            prefs.edit().putStringSet(key, expected).commit()
            restored.activate(LaunchSession("new", false), "different", true) { null }
            assertTrue(!prefs.contains(key))
        } finally {
            app.deleteSharedPreferences(name)
        }
    }

    @Test fun blankAccountsAndTeamsNeverWriteTheDatabase() = isolated { app ->
        for (store in listOf(WorkspaceTabMemory(app, "", "team"), WorkspaceTabMemory(app, "user", ""))) {
            store.set("mac", "w", "1")
            assertTrue(store.load().isEmpty())
            assertTrue(!store.saveHistory(listOf(WorkspaceHistoryChange(directory = "mac" to "~/private"))))
            assertEquals(WorkspaceHistoryState(), store.history())
        }
        assertTrue(app.noBackupFilesDir.listFiles().orEmpty().isEmpty())
    }
}
